defmodule PhoenixKitConsole.AlertsTest do
  @moduledoc """
  The console's own alert, "stopped checking in" (`Alerts`): when it fires and ends, who is
  told and how many, mutes by kind, the owners' switch, the test alert. What a site reports
  itself is `PhoenixKitConsole.NoticesTest`.
  """
  use PhoenixKitConsole.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitConsole.Test.Repo

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.ConsoleAgent.Items
  alias PhoenixKitConsole.{AlertNotifyWorker, Alerts, Orgs, Sites}
  alias PhoenixKitConsole.Schemas.{Alert, AlertMute, Site, SiteLink}

  @sign_in %{
    "key" => "app.shelly_sign_in",
    "kind" => "status",
    "title" => "Shelly sign-in",
    "sensitivity" => "ops",
    "source" => "app",
    "every" => "check_in"
  }

  defp status(state) do
    %{
      "kind" => "status",
      "v" => 1,
      "data" => %{"state" => state, "text" => "Expired since 14:25"},
      "attention" => state,
      "at" => 1_765_000_000
    }
  end

  defp manifest, do: [@sign_in]

  defp check(s, items, manifest \\ manifest()) do
    next = token()
    hash = Items.manifest_hash(manifest)

    {200, %{"status" => "ok"} = reply} =
      check_in(s.link_id, s.keys, s.token, next,
        extra: %{"items" => items, "manifest" => manifest, "manifest_hash" => hash}
      )

    {%{s | token: next}, reply}
  end

  defp alert(s, key), do: Repo.get_by(Alert, site_uuid: s.site_id, alert_key: key)

  defp jobs, do: all_enqueued(worker: AlertNotifyWorker)

  defp team(s) do
    team = Repo.update!(change(s.org, type: "team"))
    operator = user_fixture()
    viewer = user_fixture()
    {:ok, _} = Orgs.add_member(team, operator.email, "operator", s.user)
    {:ok, _} = Orgs.add_member(team, viewer.email, "viewer", s.user)
    %{org: team, operator: operator, viewer: viewer}
  end

  defp notices(action) do
    Repo.all(
      from(e in Entry,
        where: e.module == "console" and e.resource_type == "console_site" and e.action == ^action
      )
    )
  end

  defp age(s, seconds) do
    at = DateTime.utc_now() |> DateTime.add(-seconds) |> DateTime.truncate(:second)

    Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id),
      set: [last_check_in_at: at]
    )
  end

  defp stale(s) do
    {s, _} = check(s, %{})
    age(s, 3_600)
    :ok = Alerts.sweep(uptime: 100_000)
    s
  end

  describe "items carry no alert" do
    test "a manifest entry's notify is dropped, and bad readings raise nothing" do
      s = linked_site()
      entry = Map.put(@sign_in, "notify", "error")
      {s, _} = check(s, %{"app.shelly_sign_in" => status("error")}, [entry])
      {_s, _} = check(s, %{"app.shelly_sign_in" => status("error")}, [entry])

      link = Repo.get!(SiteLink, s.link_id)
      refute Enum.any?(link.manifest, &Map.has_key?(&1, "notify"))
      assert Repo.aggregate(Alert, :count) == 0
      assert jobs() == []
    end
  end

  describe "who is told" do
    test "owners and operators, not viewers nor people who muted the alert, with no actor" do
      s = linked_site()
      t = team(s)
      muted = user_fixture()
      notices_only = user_fixture()
      {:ok, _} = Orgs.add_member(t.org, muted.email, "operator", s.user)
      {:ok, _} = Orgs.add_member(t.org, notices_only.email, "operator", s.user)
      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_muted(site, muted, true, "alerts")
      # Muting the site's notices leaves "stopped checking in" on.
      :ok = Alerts.set_muted(site, notices_only, true, "notices")

      _s = stale(s)
      [job] = jobs()
      :ok = perform_job(AlertNotifyWorker, job.args)
      sent = notices("console.site_stale")

      assert Enum.sort(Enum.map(sent, & &1.target_uuid)) ==
               Enum.sort([s.user.uuid, t.operator.uuid, notices_only.uuid])

      assert Enum.all?(sent, &is_nil(&1.actor_uuid))

      # A retry sends nobody anything twice.
      :ok = perform_job(AlertNotifyWorker, job.args)
      assert length(notices("console.site_stale")) == 3
    end

    test "mutes are per kind, and unmuting one leaves the other" do
      s = linked_site()
      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_muted(site, s.user, true, "alerts")
      :ok = Alerts.set_muted(site, s.user, true, "notices")
      :ok = Alerts.set_muted(site, s.user, true, "notices")
      assert Repo.aggregate(AlertMute, :count) == 2
      :ok = Alerts.set_muted(site, s.user, false, "alerts")
      refute Alerts.muted?(s.site_id, s.user.uuid, "alerts")
      assert Alerts.muted?(s.site_id, s.user.uuid, "notices")
      assert Alerts.muted_sites(s.user.uuid, [s.site_id], "notices") == MapSet.new([s.site_id])
      assert Alerts.muted_sites(s.user.uuid, [s.site_id]) == MapSet.new()
    end

    test "the text names the site by its address's host" do
      _s = stale(linked_site())
      [job] = jobs()
      :ok = perform_job(AlertNotifyWorker, job.args)
      [entry] = notices("console.site_stale")
      assert entry.metadata["notification_text"] =~ "stopped checking in (last seen"
    end

    test "a test alert reaches the person who pressed it, once per 10 minutes" do
      s = linked_site()
      t = team(s)
      site = Repo.get!(Site, s.site_id)

      assert :ok = Alerts.send_test(site, s.user)
      assert {:error, :too_soon} = Alerts.send_test(site, s.user)
      assert {:error, :forbidden} = Alerts.send_test(site, t.viewer)

      [entry] = notices("console.alert_test")
      assert entry.target_uuid == s.user.uuid
      assert entry.actor_uuid == nil
    end

    test "visible? follows the person's level in the organisation now" do
      s = linked_site()
      t = team(s)
      n = %{metadata: %{"org_uuid" => t.org.uuid}}
      assert AlertNotifyWorker.visible?(n, s.user)
      assert AlertNotifyWorker.visible?(n, t.operator)
      refute AlertNotifyWorker.visible?(n, t.viewer)
      refute AlertNotifyWorker.visible?(n, user_fixture())
    end

    test "clean_title" do
      assert Alerts.clean_title("  Shelly\tsign-in \u2066x\u2069 ") == "Shelly sign-in x"
      assert Alerts.clean_title("https://a.b/c") == nil
      assert Alerts.clean_title("nordswitch.eu", domains: true) == "nordswitch.eu"
      assert Alerts.clean_title("1https://evil.com", domains: true) == nil
    end
  end

  describe "the console's own alerts" do
    test "a site silent while the console was down gets its quiet time from the restart" do
      s = linked_site()
      {s, _} = check(s, %{})
      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id), set: [last_delay: 3_600])
      age(s, 4 * 3_600)

      # Up for 20 minutes: the hourly site hasn't missed three check-ins since.
      :ok = Alerts.sweep(uptime: 1_200)
      refute alert(s, Alerts.stale_key())

      :ok = Alerts.sweep(uptime: 4 * 3_600)
      assert %Alert{state: "firing"} = alert(s, Alerts.stale_key())
    end

    test "no test alert while the site's alerts are off" do
      s = linked_site()
      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_enabled(site, s.user, false)
      assert {:error, :disabled} = Alerts.send_test(Repo.get!(Site, s.site_id), s.user)
      # A page still holding the site from before the switch.
      assert {:error, :disabled} = Alerts.send_test(site, s.user)
    end

    test "nothing fires while the console has just started" do
      s = linked_site()
      age(s, 3_600)
      :ok = Alerts.sweep(uptime: 30)
      refute alert(s, Alerts.stale_key())
    end

    test "a site that stopped checking in, and is back on its next check-in" do
      s = linked_site()
      {s, _} = check(s, %{})
      age(s, 3_600)

      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "firing", source: "console"} = alert(s, Alerts.stale_key())
      assert [%{args: %{"transition" => "firing"}}] = jobs()
      :ok = Alerts.sweep(uptime: 100_000)
      assert length(jobs()) == 1

      [job] = jobs()
      :ok = perform_job(AlertNotifyWorker, job.args)
      [entry] = notices("console.site_stale")
      assert entry.metadata["notification_text"] =~ "shop.example stopped checking in (last seen"

      {_s, _} = check(s, %{})
      assert %Alert{state: "ok"} = alert(s, Alerts.stale_key())
      assert Enum.any?(jobs(), &(&1.args["transition"] == "resolved"))
    end

    test "a site whose heartbeats land but payloads fail is no longer \"stopped checking in\"" do
      s = linked_site()
      {s, _} = check(s, %{})
      age(s, 3_600)
      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "firing"} = alert(s, Alerts.stale_key())

      # The heartbeat step committed; the payload step never reached checked_in/1.
      age(s, 0)
      :ok = Alerts.sweep(uptime: 100_000)
      assert %Alert{state: "ok"} = alert(s, Alerts.stale_key())
    end

    test "never for an unlinked or forked site" do
      s = linked_site()
      age(s, 3_600)
      Repo.update_all(from(l in SiteLink, where: l.uuid == ^s.link_id), set: [status: "forked"])
      :ok = Alerts.sweep(uptime: 100_000)
      refute alert(s, Alerts.stale_key())

      s2 = linked_site()
      age(s2, 3_600)
      Sites.unlink_site(s2.site_id, :site)
      :ok = Alerts.sweep(uptime: 100_000)
      refute alert(s2, Alerts.stale_key())
    end
  end

  describe "migration V10" do
    test "the active links' manifest hashes are cleared, and the site sends its manifest again" do
      s = linked_site()
      {s, _} = check(s, %{"app.shelly_sign_in" => status("ok")})
      assert Repo.get!(SiteLink, s.link_id).manifest_hash

      for sql <- PhoenixKitConsole.Migrations.down_v10_statements("public"), do: Repo.query!(sql)
      for sql <- PhoenixKitConsole.Migrations.up_v10_statements("public"), do: Repo.query!(sql)
      assert Repo.get!(SiteLink, s.link_id).manifest_hash == nil

      hash = Items.manifest_hash(manifest())
      next = token()

      assert {200, %{"refused" => %{"manifest" => "needed"}}} =
               check_in(s.link_id, s.keys, s.token, next,
                 extra: %{"items" => %{}, "manifest_hash" => hash}
               )

      s = %{s | token: next}
      {_s, reply} = check(s, %{})
      refute Map.has_key?(reply, "refused")
    end
  end

  describe "migration V11" do
    test "item and \"not reported\" alerts are kept, closed; the stale alert and its mutes stay" do
      s = stale(linked_site())
      site = Repo.get!(Site, s.site_id)
      :ok = Alerts.set_muted(site, s.user, true, "alerts")
      :ok = Alerts.set_muted(site, s.user, true, "notices")

      for sql <- PhoenixKitConsole.Migrations.down_v11_statements("public"), do: Repo.query!(sql)
      # Back at V10: one mute per person and site, and an item alert of the old kind.
      assert Repo.aggregate(AlertMute, :count) == 1

      Repo.query!(
        "INSERT INTO phoenix_kit_console_alerts (site_uuid, alert_key, source, threshold, state) " <>
          "VALUES ($1, 'app.shelly_sign_in', 'item', 'error', 'firing')",
        [Ecto.UUID.dump!(s.site_id)]
      )

      for sql <- PhoenixKitConsole.Migrations.up_v11_statements("public"), do: Repo.query!(sql)

      # Nothing is deleted: the item alert is closed, as retired.
      assert %Alert{state: "closed", close_reason: "retired"} =
               Repo.get_by!(Alert, alert_key: "app.shelly_sign_in")

      assert %Alert{state: "firing"} = Repo.get_by!(Alert, alert_key: Alerts.stale_key())
      assert [%AlertMute{kind: "alerts"}] = Repo.all(AlertMute)
    end

    test "retiring an organisation deletes its sites' alerts, mutes and notices" do
      s = stale(linked_site())
      :ok = Alerts.set_muted(Repo.get!(Site, s.site_id), s.user, true, "notices")
      link = Repo.get!(SiteLink, s.link_id)

      PhoenixKitConsole.Notices.receive(link, [
        %{
          "id" => "evt_000000001",
          "seq" => 1,
          "key" => "x.y",
          "state" => "open",
          "level" => "warning",
          "title" => "T"
        }
      ])

      assert Repo.aggregate(PhoenixKitConsole.Schemas.Notice, :count) == 1
      Repo.delete!(s.user)
      refute alert(s, Alerts.stale_key())
      assert Repo.aggregate(AlertMute, :count) == 0
      assert Repo.aggregate(PhoenixKitConsole.Schemas.Notice, :count) == 0
      assert Repo.aggregate(PhoenixKitConsole.Schemas.NoticeEvent, :count) == 0
    end
  end
end
