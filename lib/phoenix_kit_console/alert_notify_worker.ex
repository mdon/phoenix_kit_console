defmodule PhoenixKitConsole.AlertNotifyWorker do
  @moduledoc """
  Sends one notice of the console's own alert, "site stopped checking in"
  (`PhoenixKitConsole.Alerts`): a transition of one alert, in one generation. Inserted in
  the sweep's own transaction; a duplicate or a retry sends nobody anything twice.

  When it runs it reads the alert again and sends nothing if the alert went, closed,
  moved to another generation, or the site's alerts were switched off. Otherwise it tells
  each **owner and operator** of the site's organisation, read now (never viewers, never
  someone who left or was demoted meanwhile), who hasn't muted the site: one
  `PhoenixKit.Activity` entry each, with the person as its target and no actor (core
  skips a notification whose target is its actor), worded in the person's language.
  Core's notifications deliver it: the bell, and email, Telegram or push for those who
  turned that channel on for Console → Site alerts.

  Within the caps, counted from the notices already sent (under a per-organisation
  advisory lock, so two jobs can't both take the last one):
  `console_alert_notices_per_org_hour` (50), and `alert_notices_per_recipient_hour` (20)
  per person, counted together with the site notices a person got
  (`PhoenixKitConsole.NoticeNotifyWorker`). Over a cap the notice is counted on the alert
  (`suppressed_count`) and dropped. A retry never sends a person the same notice twice
  (each entry names its notice).
  """
  use Oban.Worker, queue: :default, max_attempts: 5

  use Gettext, backend: PhoenixKitConsole.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.{Alerts, Authz, Limits, Orgs, Sites, TeamNotices}
  alias PhoenixKitConsole.Schemas.{Alert, AlertMute, Site}

  @stale_actions ~w(console.site_stale console.site_back)
  @test_action "console.alert_test"

  @doc "Every action an alert notice is logged with (the notification type's)."
  @spec actions() :: [String.t()]
  def actions, do: @stale_actions ++ [@test_action]

  @doc false
  # The actions counted under a person's hourly cap (the test alert is not).
  def capped_actions, do: @stale_actions

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"alert_uuid" => uuid, "generation" => generation, "transition" => transition}
      })
      when transition in ["firing", "resolved"] do
    repo().transaction(fn -> deliver(uuid, generation, transition) end)
    :ok
  end

  def perform(_job), do: :ok

  # The organisation's lock first, then the alert read under a share lock: a check-in that
  # resolves it meanwhile waits for this to commit, so nothing is sent about a state that
  # already passed.
  defp deliver(uuid, generation, transition) do
    with %Alert{site_uuid: site_uuid} <- repo().get(Alert, uuid),
         %Site{org_uuid: org_uuid} <- repo().get(Site, site_uuid),
         _ <- lock(org_uuid),
         %Alert{} = alert <-
           repo().one(from(a in Alert, where: a.uuid == ^uuid, lock: "FOR SHARE")),
         true <- current?(alert, generation, transition),
         %Site{alerts_enabled: true, status: status} = site when status != "unlinked" <-
           repo().get(Site, site_uuid) do
      notice = notice(alert, site, transition)

      if within_org_cap?(site, notice.key),
        do: send_all(alert, site, notice),
        else: suppressed(alert)
    end
  end

  # The alert is still in the state this notice is about.
  defp current?(%Alert{generation: g, state: state}, g, "firing"),
    do: state in ["firing", "resolving"]

  defp current?(%Alert{generation: g, state: "ok"}, g, "resolved"), do: true
  defp current?(_alert, _generation, _transition), do: false

  defp lock(org_uuid) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_alerts:" <> org_uuid
    ])
  end

  # ── what the notice says ──────────────────────────────────────────────

  defp notice(alert, site, transition) do
    %{
      kind: :stale,
      transition: transition,
      key: "#{alert.uuid}:#{alert.generation}:#{transition}",
      action: if(transition == "firing", do: "console.site_stale", else: "console.site_back"),
      link: Routes.path("/admin/console/sites/#{site.uuid}"),
      when: alert.opened_at || alert.last_observed_at
    }
  end

  defp text(%{kind: :stale, transition: "firing", when: at}, site),
    do: gettext("%{site} stopped checking in (last seen %{when}).", site: site, when: time(at))

  defp text(%{kind: :stale, transition: "resolved"}, site),
    do: gettext("%{site} is checking in again.", site: site)

  defp time(nil), do: "—"
  defp time(%DateTime{} = at), do: Calendar.strftime(at, "%d %b %H:%M UTC")

  @doc false
  # How a site is named in a notification: the host of the address it was linked from,
  # which the site can't change later (its name it can, on every check-in).
  def site_name(site) do
    host = linked_host(site)

    # A plain host as it is (the last labels decide whose it is, so a long one keeps its
    # end).
    if is_binary(host) and Regex.match?(~r/\A[a-z0-9.\-:\[\]]{1,253}\z/, host),
      do: keep_end(host),
      else:
        Alerts.clean_title(host || Sites.display_name(site), domains: true) || gettext("a site")
  end

  defp linked_host(%{url: url}) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  defp linked_host(_site), do: nil

  defp keep_end(host),
    do: if(String.length(host) > 80, do: "…" <> String.slice(host, -79, 79), else: host)

  # ── who, and how many ─────────────────────────────────────────────────

  @doc false
  # Owners and operators of the organisation now, minus those who muted the site.
  def recipients(%Site{} = site) do
    muted =
      repo().all(
        from(m in AlertMute,
          where: m.site_uuid == ^site.uuid and m.kind == "alerts",
          select: m.user_uuid
        )
      )

    for %{membership: m, user: user} <- Orgs.members(site.org_uuid),
        :receive_alerts in Authz.grants(m.role),
        user.is_active != false,
        m.user_uuid not in muted,
        do: m.user_uuid
  end

  defp within_org_cap?(site, key),
    do:
      sent(org_query(site.org_uuid, @stale_actions), key) <
        Limits.config(:console_alert_notices_per_org_hour, 50)

  # Distinct notices sent in the last hour, other than this one (a retry finishing its
  # recipients is no new notice).
  defp sent(query, key) do
    query
    |> where([e], fragment("?->>'notice_key'", e.metadata) != ^key)
    |> select([e], count(fragment("DISTINCT ?->>'notice_key'", e.metadata)))
    |> repo().one()
  end

  defp base_query(actions) do
    since = DateTime.utc_now() |> DateTime.add(-3_600, :second)

    from(e in Entry,
      where: e.action in ^actions and e.resource_type == "console_site",
      where: e.inserted_at >= ^since
    )
  end

  defp org_query(org_uuid, actions),
    do: where(base_query(actions), [e], fragment("?->>'org_uuid'", e.metadata) == ^org_uuid)

  defp send_all(alert, site, notice) do
    skipped =
      site
      |> recipients()
      |> told_it_fired(notice)
      |> Enum.sort()
      |> Enum.count(fn user_uuid ->
        # In order, so two jobs never wait on each other's people; whether it was sent
        # already is read under the lock.
        lock_recipient(user_uuid)

        cond do
          already_sent?(user_uuid, notice.key) ->
            false

          within_recipient_cap?(user_uuid) ->
            log(site, user_uuid, notice)
            false

          true ->
            true
        end
      end)

    if skipped > 0, do: suppressed(alert)
  end

  # "Back to normal" goes only to the people who were told it needed attention (a firing
  # notice not sent, or sent before someone was promoted or unmuted, tells nobody this).
  defp told_it_fired(user_uuids, %{transition: "resolved", key: key}) do
    firing = String.replace_suffix(key, ":resolved", ":firing")

    told =
      repo().all(
        from(e in Entry,
          where: e.target_uuid in ^user_uuids and e.resource_type == "console_site",
          where: fragment("?->>'notice_key'", e.metadata) == ^firing,
          select: e.target_uuid
        )
      )

    Enum.filter(user_uuids, &(&1 in told))
  end

  defp told_it_fired(user_uuids, _notice), do: user_uuids

  @doc false
  def lock_recipient(user_uuid) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_alerts_user:" <> user_uuid
    ])
  end

  defp already_sent?(user_uuid, key) do
    repo().exists?(
      from(e in Entry,
        where: e.target_uuid == ^user_uuid and e.resource_type == "console_site",
        where: fragment("?->>'notice_key'", e.metadata) == ^key
      )
    )
  end

  @doc false
  # Every alert and site notice counts (the test alert doesn't): no site, and no several
  # organisations together, send one person more than the cap.
  def within_recipient_cap?(user_uuid) do
    since = DateTime.utc_now() |> DateTime.add(-3_600, :second)

    repo().aggregate(
      from(e in Entry,
        where:
          e.target_uuid == ^user_uuid and
            e.action in ^(@stale_actions ++ PhoenixKitConsole.NoticeNotifyWorker.actions()),
        where: e.inserted_at >= ^since
      ),
      :count
    ) < Limits.config(:alert_notices_per_recipient_hour, 20)
  end

  defp suppressed(alert) do
    repo().update_all(from(a in Alert, where: a.uuid == ^alert.uuid),
      inc: [suppressed_count: 1]
    )
  end

  # A notice that couldn't be written raises, so the job rolls back and Oban retries it
  # (nobody gets it twice: each entry names its notice).
  defp log(site, user_uuid, notice) do
    TeamNotices.in_recipient_locale(user_uuid, fn ->
      {:ok, _} = log_entry(site, user_uuid, notice)
    end)
  end

  defp log_entry(site, user_uuid, notice) do
    PhoenixKit.Activity.log(%{
      action: notice.action,
      module: "console",
      mode: "auto",
      # No actor: core skips a notification whose target is its actor.
      actor_uuid: nil,
      target_uuid: user_uuid,
      resource_type: "console_site",
      resource_uuid: site.uuid,
      metadata: %{
        "org_uuid" => site.org_uuid,
        "site_uuid" => site.uuid,
        "notice_key" => notice.key,
        "notification_text" => text(notice, site_name(site)),
        "notification_title" => gettext("Site alert"),
        "notification_icon" => icon(notice),
        "notification_link" => notice.link,
        "notification_action" => gettext("Open the console")
      }
    })
  end

  defp icon(%{transition: "resolved"}), do: "hero-check-circle"
  defp icon(_), do: "hero-signal-slash"

  # ── the test alert ────────────────────────────────────────────────────

  @doc false
  def recent_test?(user_uuid) do
    since = DateTime.utc_now() |> DateTime.add(-600, :second)

    repo().exists?(
      from(e in Entry,
        where: e.target_uuid == ^user_uuid and e.action == @test_action,
        where: e.inserted_at >= ^since
      )
    )
  end

  @doc false
  # At most once per person in 10 minutes, under the person's lock (two clicks at once
  # send one).
  def send_test_once(%Site{} = site, user_uuid) do
    {:ok, result} =
      repo().transaction(fn ->
        lock_recipient(user_uuid)
        if recent_test?(user_uuid), do: {:error, :too_soon}, else: send_test(site, user_uuid)
      end)

    result
  end

  @doc false
  # Through the same path as a real notice, to the person who pressed it (logged with no
  # actor, or core would skip it as their own action).
  def send_test(%Site{} = site, user_uuid) do
    TeamNotices.in_recipient_locale(user_uuid, fn ->
      PhoenixKit.Activity.log(%{
        action: @test_action,
        module: "console",
        mode: "manual",
        actor_uuid: nil,
        target_uuid: user_uuid,
        resource_type: "console_site",
        resource_uuid: site.uuid,
        metadata: %{
          "org_uuid" => site.org_uuid,
          "site_uuid" => site.uuid,
          "notification_text" =>
            gettext("A test alert for %{site}: alerts reach you here.", site: site_name(site)),
          "notification_title" => gettext("Site alert"),
          "notification_icon" => "hero-bell-alert",
          "notification_link" => Routes.path("/admin/console/sites/#{site.uuid}"),
          "notification_action" => gettext("Open the console")
        }
      })
    end)

    :ok
  end

  # ── the notification type ─────────────────────────────────────────────

  @doc """
  For core's notifications (the type's `visible` check): whether `user` still receives
  alerts of the organisation a notice is about. Delivered by email or Telegram after the
  person left or was made a viewer, it goes out with its line only.
  """
  @spec visible?(map(), map()) :: boolean()
  def visible?(notification, %{uuid: user_uuid} = user) do
    with true <- Map.get(user, :is_active) != false,
         org_uuid when is_binary(org_uuid) <- org_of(notification),
         role when is_binary(role) <- Orgs.role(org_uuid, user_uuid) do
      :receive_alerts in Authz.grants(role)
    else
      _ -> false
    end
  end

  def visible?(_notification, _user), do: false

  defp org_of(%{metadata: %{"org_uuid" => org_uuid}}) when is_binary(org_uuid), do: org_uuid

  defp org_of(%{activity: %Entry{metadata: %{"org_uuid" => org_uuid}}}) when is_binary(org_uuid),
    do: org_uuid

  defp org_of(%{activity_uuid: uuid}) when is_binary(uuid) do
    case repo().get(Entry, uuid) do
      %Entry{metadata: %{"org_uuid" => org_uuid}} -> org_uuid
      _ -> nil
    end
  end

  defp org_of(_), do: nil

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
