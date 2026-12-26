defmodule PhoenixKitConsole.NoticesTest do
  @moduledoc """
  Notices a site sends (`PhoenixKitConsole.Notices`, `NoticeNotifyWorker`): on the wire,
  the text, incidents and events, the owners' controls, the limits and the hold, and who is
  told in what words.
  """
  use PhoenixKitConsole.DataCase, async: false
  use Oban.Testing, repo: PhoenixKitConsole.Test.Repo

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKit.Activity.Entry
  alias PhoenixKitConsole.{Alerts, NoticeNotifyWorker, Notices, Orgs}
  alias PhoenixKitConsole.Schemas.{Notice, NoticeEvent, Site, SiteLink}

  setup do
    Process.put(:seq, 0)
    :ok
  end

  defp event(key, attrs \\ []) do
    seq = Process.get(:seq) + 1
    Process.put(:seq, seq)

    %{
      "id" => Keyword.get(attrs, :id, "evt_" <> Integer.to_string(seq) <> "_abcdefgh"),
      "seq" => Keyword.get(attrs, :seq, seq),
      "key" => key,
      "state" => Keyword.get(attrs, :state, "open"),
      "level" => Keyword.get(attrs, :level, "critical"),
      "title" => Keyword.get(attrs, :title, "Shelly signed out all accounts"),
      "message" => Keyword.get(attrs, :message, "Boilers can't be controlled."),
      "at" => "2026-12-26T14:25:00Z"
    }
  end

  defp resolved(key, attrs \\ []),
    do:
      event(
        key,
        [state: "resolved", title: nil, message: Keyword.get(attrs, :message)] ++ attrs
      )

  # One check-in carrying `notices`; returns the new state and the reply.
  defp send_notices(s, notices) do
    next = token()

    {200, %{"status" => "ok"} = reply} =
      check_in(s.link_id, s.keys, s.token, next, extra: %{"notices" => notices})

    {%{s | token: next}, reply}
  end

  defp site(s), do: Repo.get!(Site, s.site_id)
  defp link(s), do: Repo.get!(SiteLink, s.link_id)
  defp incidents, do: Repo.all(from(n in Notice, order_by: n.uuid))
  defp jobs, do: all_enqueued(worker: NoticeNotifyWorker)

  defp run_jobs do
    # In the order they were inserted, as Oban runs them.
    for job <- Enum.sort_by(jobs(), & &1.id), do: :ok = perform_job(NoticeNotifyWorker, job.args)
    :ok
  end

  defp entries(action \\ nil) do
    q = from(e in Entry, where: e.module == "console" and e.resource_type == "console_site")
    q = if action, do: where(q, [e], e.action == ^action), else: q
    Repo.all(q)
  end

  defp team(s) do
    team = Repo.update!(change(s.org, type: "team"))
    operator = user_fixture()
    viewer = user_fixture()
    {:ok, _} = Orgs.add_member(team, operator.email, "operator", s.user)
    {:ok, _} = Orgs.add_member(team, viewer.email, "viewer", s.user)
    %{org: team, operator: operator, viewer: viewer}
  end

  defp set_limit(key, value) do
    Application.put_env(:phoenix_kit_console, key, value)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, key) end)
  end

  describe "on the wire" do
    test "the reply says the console takes notices, and acks what it stored" do
      s = linked_site()
      {s, reply} = send_notices(s, [])
      assert reply["capabilities"]["notices"] == 1
      refute Map.has_key?(reply["capabilities"], "alerts")

      e = event("shelly.signed_out")
      {_s, reply} = send_notices(s, [e])
      assert reply["notices_ack"] == [e["id"]]
      refute Map.has_key?(reply, "notices_refused")

      assert [%Notice{state: "open", level: "critical", occurrences: 1} = n] = incidents()
      assert n.title == "Shelly signed out all accounts"
      assert [%NoticeEvent{seq: 1, reported_at: "2026-12-26T14:25:00Z"}] = Repo.all(NoticeEvent)
    end

    test "a check-in without notices has no notices_ack" do
      s = linked_site()
      next = token()
      {200, reply} = check_in(s.link_id, s.keys, s.token, next)
      refute Map.has_key?(reply, "notices_ack")
    end

    test "a resent check-in (its reply lost) stores nothing twice and acks again" do
      s = linked_site()
      e = event("shelly.signed_out")
      next = token()
      body = %{"notices" => [e]}

      {200, %{"notices_ack" => [id]}} = check_in(s.link_id, s.keys, s.token, next, extra: body)
      # The same presented token again: the console's :retry verdict.
      {200, %{"notices_ack" => [^id]}} = check_in(s.link_id, s.keys, s.token, next, extra: body)

      assert Repo.aggregate(NoticeEvent, :count) == 1
      assert [%Notice{occurrences: 1}] = incidents()
      assert length(jobs()) == 1
    end

    test "an older seq than the last of its key is acked and not applied" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", seq: 5, title: "New")])
      {_s, reply} = send_notices(s, [event("k.a", seq: 3, title: "Old")])
      assert length(reply["notices_ack"]) == 1
      assert [%Notice{title: "New", occurrences: 1}] = incidents()
      assert Repo.aggregate(NoticeEvent, :count) == 1
    end

    test "a failure while storing notices acks none and costs the check-in nothing" do
      s = linked_site()
      bogus = %{link(s) | site_uuid: Ecto.UUID.generate()}

      {:ok, result} =
        Repo.transaction(fn ->
          r = Notices.receive_safely(bogus, [event("k.a")])
          # The transaction is still usable.
          assert Repo.aggregate(Site, :count) >= 1
          r
        end)

      assert result == %{ack: [], refused: %{}}
    end
  end

  describe "the text" do
    test "invalid notices are refused for good, and say why" do
      s = linked_site()

      bad = [
        event("Bad Key"),
        event("console.stale"),
        event("k.level", level: "panic"),
        event("k.title", title: String.duplicate("x", 121)),
        event("k.message", message: String.duplicate("x", 1_001)),
        event("k.notitle", title: nil),
        event("k.seq", seq: 0),
        event("k.id", id: "short")
      ]

      {_s, reply} = send_notices(s, bad)
      assert reply["notices_ack"] == []
      assert map_size(reply["notices_refused"]) == length(bad)
      assert Enum.all?(Map.values(reply["notices_refused"]), &(&1 == "invalid"))
      assert incidents() == []
      # JSON can't carry it, but a decoder may hand anything over.
      assert {:refused, "invalid"} = Notices.validate(event("k.utf", title: <<0xFF, 0xFE>>))
    end

    test "lengths count code points, as the columns do: one long grapheme is refused, not a 500" do
      s = linked_site()
      # One grapheme, 121 code points.
      e = event("k.marks", title: "a" <> String.duplicate("\u0301", 120))
      {_s, reply} = send_notices(s, [e])
      assert reply["notices_refused"] == %{e["id"] => "invalid"}
    end

    test "a level that isn't one is refused, even false" do
      assert {:refused, "invalid"} = Notices.validate(event("k.a", level: false))
      assert {:ok, %{level: "warning"}} = Notices.validate(Map.delete(event("k.a"), "level"))
    end

    test "the site's time is kept only as a timestamp, in one form" do
      s = linked_site()
      bad = Map.put(event("k.a"), "at", "2026-12-26\u0000")
      odd = Map.put(event("k.b"), "at", "2026-12-26T16:25:00.123+02:00")
      {_s, reply} = send_notices(s, [bad, odd])
      assert length(reply["notices_ack"]) == 2

      assert Repo.all(from(e in NoticeEvent, order_by: e.event_key, select: e.reported_at)) ==
               [nil, "2026-12-26T14:25:00Z"]
    end

    test "controls, bidi and zero-width marks go; the title is one line; the message keeps its lines" do
      {:ok, e} =
        Notices.validate(
          event("k.a",
            title: "Sign\u202E in\n\tagain\u200B\u0000",
            message: "Line one\r\n\r\n\r\n\r\nLine two  \u2066x\u2069"
          )
        )

      assert e.title == "Sign in again"
      assert e.message == "Line one\n\nLine two x"

      {:ok, e} =
        Notices.validate(
          event("k.b",
            title: "A\u00ADB\u034FC\u3164D",
            message: "one\u2028two\u2029\u2029\u2029\u2029three"
          )
        )

      assert e.title == "ABCD"
      assert e.message == "one\ntwo\n\nthree"
    end

    test "for a notification: one line, links removed, at most 200 characters" do
      text =
        "Sign in at https://evil.example/x or www.evil.example, evil.example/path, " <>
          "mail me@evil.example, see 10.0.0.1 or nordswitch.eu\nnow"

      out = Notices.for_notification(text)
      refute out =~ "evil"
      refute out =~ "10.0.0.1"
      refute out =~ "nordswitch.eu"
      refute out =~ "\n"
      assert out =~ "[link removed]"
      assert String.length(Notices.for_notification(String.duplicate("é ", 300))) == 200
      assert Notices.for_notification(nil) == nil

      out = Notices.for_notification("Go to пример.рф, evil｡com or call tel:+12025550123")
      refute out =~ "пример"
      refute out =~ "evil"
      refute out =~ "2025550123"
    end

    test "the host a notice is from: as linked, its end kept when long" do
      long = String.duplicate("a", 60) <> ".trusted.example.com.evil.net"
      site = %Site{url: "https://" <> long <> "/", name: "Trusted"}
      name = PhoenixKitConsole.AlertNotifyWorker.site_name(site)
      assert String.ends_with?(name, ".evil.net")
      assert String.length(name) <= 80

      assert PhoenixKitConsole.AlertNotifyWorker.site_name(%Site{url: "https://www.example.org"}) ==
               "www.example.org"
    end
  end

  describe "incidents" do
    test "a repeat updates it (latest text, first kept); a higher level tells people again" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", level: "warning", title: "First")])
      {s, _} = send_notices(s, [event("k.a", level: "warning", title: "Second")])

      assert [%Notice{occurrences: 2, title: "Second", first_title: "First"}] = incidents()
      assert length(jobs()) == 1

      {_s, _} = send_notices(s, [event("k.a", level: "critical", title: "Worse")])
      assert [%Notice{level: "critical", notified_level: "critical"}] = incidents()

      assert [%{args: %{"transition" => "opened"}}, %{args: %{"transition" => "escalated"}}] =
               Enum.sort_by(jobs(), & &1.id)
    end

    test "a resolve closes it and tells the people told; the next open is a new incident" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a")])
      run_jobs()
      {s, _} = send_notices(s, [resolved("k.a", message: "Signed in again")])

      assert [%Notice{state: "resolved", resolution_message: "Signed in again"}] = incidents()
      run_jobs()
      [entry] = entries("console.notice_resolved_critical")
      assert entry.target_uuid == s.user.uuid
      assert entry.metadata["notification_text"] =~ "reports resolved: Shelly signed out"
      assert entry.metadata["notification_text"] =~ "Signed in again"

      set_limit(:notice_cooldown_seconds, 0)
      {_s, _} = send_notices(s, [event("k.a")])
      assert [%Notice{state: "resolved"}, %Notice{state: "open"}] = incidents()
    end

    test "a resolve tells at the level people were told, though the level rose meanwhile" do
      set_limit(:notices_notified_per_site_hour, 1)
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      run_jobs()
      # Held now (one told this hour): the rise to critical tells nobody.
      {s, _} = send_notices(s, [event("k.b"), event("k.a", level: "critical")])
      {_s, _} = send_notices(s, [resolved("k.a")])
      run_jobs()

      assert [entry] = entries("console.notice_resolved_warning")
      assert entry.target_uuid == s.user.uuid
    end

    test "a repeat while waiting out the cooldown doesn't tell at once; a worse one does" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      run_jobs()
      {s, _} = send_notices(s, [resolved("k.a")])
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      before = length(jobs())

      {s, _} = send_notices(s, [event("k.a", level: "warning", title: "Again")])
      assert length(jobs()) == before
      assert Enum.any?(incidents(), &(&1.delivery == "cooldown"))

      {_s, _} = send_notices(s, [event("k.a", level: "critical")])
      assert length(jobs()) == before + 1
    end

    test "a cooldown the sweep finds blocked meanwhile stays untold" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      run_jobs()
      {s, _} = send_notices(s, [resolved("k.a")])
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      assert %Notice{delivery: "cooldown"} = Repo.get_by!(Notice, event_key: "k.a", state: "open")
      before = length(jobs())

      :ok = Notices.configure(site(s), s.user, mode: "block")
      :ok = Notices.sweep(DateTime.add(DateTime.utc_now(), 3_600))
      assert length(jobs()) == before
      assert %Notice{notified_level: nil} = Repo.get_by!(Notice, event_key: "k.a", state: "open")
    end

    test "a cooldown that comes due while the site is held waits for the hold to end" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      run_jobs()
      {s, _} = send_notices(s, [resolved("k.a")])
      {s, _} = send_notices(s, [event("k.a", level: "warning")])
      held_until = DateTime.add(DateTime.utc_now(), 7_200) |> DateTime.truncate(:second)
      Repo.update!(change(site(s), notices_held_until: held_until))

      :ok = Notices.sweep(DateTime.add(DateTime.utc_now(), 3_600))

      assert %Notice{delivery: "cooldown", notify_after: ^held_until} =
               Repo.get_by!(Notice, event_key: "k.a", state: "open")

      before = length(jobs())
      :ok = Notices.sweep(DateTime.add(held_until, 1))
      assert length(jobs()) == before + 1
    end

    test "a resolve of nothing open is kept as an event and changes nothing" do
      s = linked_site()
      {_s, reply} = send_notices(s, [resolved("k.never")])
      assert length(reply["notices_ack"]) == 1
      assert incidents() == []
      assert [%NoticeEvent{notice_uuid: nil, state: "resolved"}] = Repo.all(NoticeEvent)
    end

    test "re-opened within the cooldown waits for the sweep, which sends it if still open" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a")])
      run_jobs()
      {s, _} = send_notices(s, [resolved("k.a")])
      {_s, _} = send_notices(s, [event("k.a")])

      [_, again] = incidents()
      assert again.delivery == "cooldown"
      assert again.notify_after
      before = length(jobs())

      :ok = Notices.sweep()
      assert length(jobs()) == before

      :ok = Notices.sweep(DateTime.add(again.notify_after, 1))
      assert length(jobs()) == before + 1
      assert Repo.get!(Notice, again.uuid).delivery == "sent"
    end

    test "dismiss (owners and operators), delete and delete closed (owners only)" do
      s = linked_site()
      t = team(s)
      {_s, _} = send_notices(s, [event("k.a"), event("k.b")])
      [a, b] = Enum.sort_by(incidents(), & &1.event_key)
      site = site(s)

      assert {:error, :forbidden} = Notices.dismiss(site, a.uuid, t.viewer)
      assert :ok = Notices.dismiss(site, a.uuid, t.operator)
      assert {:error, :not_found} = Notices.dismiss(site, a.uuid, t.operator)
      assert Repo.get!(Notice, a.uuid).dismissed_by_uuid == t.operator.uuid

      assert {:error, :forbidden} = Notices.delete_closed(site, t.operator)
      assert {:ok, 1} = Notices.delete_closed(site, s.user)
      assert [%Notice{uuid: uuid}] = incidents()
      assert uuid == b.uuid

      assert {:error, :forbidden} = Notices.delete(site, b.uuid, t.operator)
      assert :ok = Notices.delete(site, b.uuid, s.user)
      assert incidents() == []
      assert Repo.aggregate(NoticeEvent, :count) == 0
    end
  end

  describe "the owners' controls" do
    test "blocked: refused for good, and nobody told" do
      s = linked_site()
      :ok = Notices.configure(site(s), s.user, mode: "block")
      e = event("k.a")
      {_s, reply} = send_notices(s, [e])
      assert reply["notices_refused"] == %{e["id"] => "blocked"}
      assert incidents() == []
    end

    test "below the minimum level: stored and shown, nobody told" do
      s = linked_site()
      {_s, _} = send_notices(s, [event("k.a", level: "info")])
      assert [%Notice{delivery: "below_level"}] = incidents()
      assert jobs() == []
    end

    test "only an owner configures, and only to known values" do
      s = linked_site()
      t = team(s)
      assert {:error, :forbidden} = Notices.configure(site(s), t.operator, min_level: "info")
      assert {:error, :invalid} = Notices.configure(site(s), s.user, min_level: "panic")
      assert {:error, :invalid} = Notices.configure(site(s), s.user, [])
      assert :ok = Notices.configure(site(s), s.user, min_level: "info")
      assert site(s).notices_min_level == "info"
    end
  end

  describe "limits" do
    test "over the hourly rate a notice is not taken now, and a resolve of an open one still is" do
      set_limit(:notices_per_site_hour, 1)
      s = linked_site()
      a = event("k.a")
      b = event("k.b")
      {s, reply} = send_notices(s, [a, b])
      assert reply["notices_ack"] == [a["id"]]
      refute Map.has_key?(reply, "notices_refused")

      r = resolved("k.a")
      {_s, reply} = send_notices(s, [r])
      assert reply["notices_ack"] == [r["id"]]
    end

    test "open incidents and stored events are capped; the page can tell storage is full" do
      set_limit(:notices_open_per_site, 1)
      s = linked_site()
      {s, reply} = send_notices(s, [event("k.a"), event("k.b")])
      assert length(reply["notices_ack"]) == 1

      set_limit(:notices_stored_per_site, 1)
      assert Notices.storage_full?(site(s))
      {_s, reply} = send_notices(s, [event("k.a", title: "Again")])
      assert reply["notices_ack"] == []
    end

    test "a flood holds the site: stored and marked held, one held notice, released by an owner" do
      set_limit(:notices_notified_per_site_hour, 2)
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a"), event("k.b"), event("k.c"), event("k.d")])

      deliveries = Repo.all(from(n in Notice, order_by: n.event_key, select: n.delivery))
      assert deliveries == ["sent", "sent", "held", "held"]
      assert Notices.held?(site(s), DateTime.utc_now())
      held = Enum.filter(jobs(), &(&1.args["transition"] == "held"))
      assert length(held) == 1

      run_jobs()
      assert [entry] = entries("console.notices_held")
      assert entry.metadata["notification_text"] =~ "sent more notices than its limit"

      :ok = Notices.configure(site(s), s.user, release: true)
      refute Notices.held?(site(s), DateTime.utc_now())
    end

    test "released: what was told before doesn't hold it again, and the held notice isn't sent" do
      set_limit(:notices_notified_per_site_hour, 2)
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a"), event("k.b"), event("k.c")])
      assert Notices.held?(site(s), DateTime.utc_now())

      :ok = Notices.configure(site(s), s.user, release: true)
      # The held notice's job runs after the release: it says nothing.
      run_jobs()
      assert entries("console.notices_held") == []

      {s, _} = send_notices(s, [event("k.d")])
      refute Notices.held?(site(s), DateTime.utc_now())
      assert Repo.get_by!(Notice, event_key: "k.d").delivery == "sent"
    end

    test "a rise while held keeps what people were told" do
      set_limit(:notices_notified_per_site_hour, 1)
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a", level: "warning"), event("k.b")])
      assert Notices.held?(site(s), DateTime.utc_now())

      {_s, _} = send_notices(s, [event("k.a", level: "critical")])

      assert %Notice{delivery: "sent", notified_level: "warning"} =
               Repo.get_by!(Notice, event_key: "k.a")
    end
  end

  describe "who is told" do
    test "owners and operators, not viewers nor who muted the notices; muting the alert doesn't" do
      s = linked_site()
      t = team(s)
      muted = user_fixture()
      alerts_muted = user_fixture()
      {:ok, _} = Orgs.add_member(t.org, muted.email, "operator", s.user)
      {:ok, _} = Orgs.add_member(t.org, alerts_muted.email, "operator", s.user)
      :ok = Alerts.set_muted(site(s), muted, true, "notices")
      :ok = Alerts.set_muted(site(s), alerts_muted, true, "alerts")

      {_s, _} = send_notices(s, [event("k.a")])
      run_jobs()
      sent = entries("console.notice_critical")

      assert Enum.sort(Enum.map(sent, & &1.target_uuid)) ==
               Enum.sort([s.user.uuid, t.operator.uuid, alerts_muted.uuid])

      assert Enum.all?(sent, &is_nil(&1.actor_uuid))

      # A retry sends nobody anything twice.
      run_jobs()
      assert length(entries("console.notice_critical")) == 3
    end

    test "the words are the console's: heading, host, title and a snippet with no link" do
      s = linked_site()

      {_s, _} =
        send_notices(s, [
          event("k.a",
            title: "Shelly signed out, see https://evil.example",
            message: "Sign in again at evil.example/login\nthen check the boilers."
          )
        ])

      run_jobs()
      [entry] = entries("console.notice_critical")
      meta = entry.metadata
      assert meta["notification_title"] == "Critical site notice"

      assert meta["notification_text"] =~
               ~r/^shop\.example reports: Shelly signed out, see \[link removed\]/

      assert meta["notification_text"] =~ "then check the boilers."
      refute JSON.encode!(meta) =~ "evil"
      assert meta["notification_link"] =~ "/sites/#{s.site_id}/notices#notice-"
    end

    test "a job about an incident that closed, or a site that was blocked meanwhile, sends nothing" do
      s = linked_site()
      {s, _} = send_notices(s, [event("k.a")])
      [opened] = jobs()
      {_s, _} = send_notices(s, [resolved("k.a")])
      :ok = perform_job(NoticeNotifyWorker, opened.args)
      assert entries() == []

      s2 = linked_site()
      {_s2, _} = send_notices(s2, [event("k.b")])
      [job] = Enum.filter(jobs(), &(&1.args["notice_uuid"] != opened.args["notice_uuid"]))
      :ok = Notices.configure(site(s2), s2.user, mode: "block")
      :ok = perform_job(NoticeNotifyWorker, job.args)
      assert entries() == []
    end

    test "a person's hourly cap counts notices and alerts together" do
      set_limit(:alert_notices_per_recipient_hour, 1)
      s = linked_site()
      {_s, _} = send_notices(s, [event("k.a"), event("k.b")])
      run_jobs()
      assert length(entries()) == 1
    end

    test "each level is its own notification type" do
      [type] = PhoenixKitConsole.notification_types()
      keys = Enum.map(type.sub_types, & &1.key)
      assert keys == ~w(alerts notices_critical notices_warning notices_info)
      critical = Enum.find(type.sub_types, &(&1.key == "notices_critical"))
      assert "console.notice_critical" in critical.actions
      refute "console.notice_warning" in critical.actions
    end
  end
end
