defmodule PhoenixKitConsole.NoticeNotifyWorker do
  @moduledoc """
  Tells people about one notice a site sent (`PhoenixKitConsole.Notices`): an incident
  that opened, rose to a higher level, or was resolved; or that a site is held over its
  limits. Inserted in the check-in's own transaction; a duplicate or a retry sends nobody
  anything twice.

  When it runs it reads the incident again and sends nothing if it went, moved on (a
  notice about an open incident that has closed, or about a level it no longer has), or
  the site's owners blocked its notices. Otherwise it tells each **owner and operator** of
  the site's organisation, read now, who hasn't muted the site's notices: one
  `PhoenixKit.Activity` entry each, with the person as its target and no actor, worded in
  the person's language. A resolve goes only to the people told the incident opened.

  The words are the console's: a heading by level ("Critical site notice", "Site
  warning", "Site notice"), "<host> reports:", the site's title and at most 200 characters
  of its message, on one line, with every link replaced (`Notices.for_notification/2`).
  The link is the console's own page of the notice.

  Each level is its own notification type (Console → Critical site notices, Site
  warnings, Site info notices), so a person can have critical ones by email or Telegram
  and the rest in the bell only. Within the caps: `notice_notifications_per_org_hour`
  (100) per organisation, and the per-person cap shared with alerts
  (`alert_notices_per_recipient_hour`, 20).
  """
  use Oban.Worker, queue: :default, max_attempts: 5

  use Gettext, backend: PhoenixKitConsole.Gettext

  import Ecto.Query

  alias PhoenixKit.Activity.Entry
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitConsole.{AlertNotifyWorker, Authz, Limits, Notices, Orgs, TeamNotices}
  alias PhoenixKitConsole.Schemas.{AlertMute, Notice, Site}

  @levels ~w(info warning critical)
  @held_action "console.notices_held"

  @doc "The actions of one level's notification type (`held` counts as a warning)."
  @spec actions(String.t()) :: [String.t()]
  def actions(level) when level in @levels do
    ["console.notice_#{level}", "console.notice_resolved_#{level}"] ++
      if(level == "warning", do: [@held_action], else: [])
  end

  @doc "Every action a site notice is logged with."
  @spec actions() :: [String.t()]
  def actions, do: Enum.flat_map(@levels, &actions/1)

  @impl Oban.Worker
  def perform(%Oban.Job{
        args: %{"notice_uuid" => uuid, "transition" => transition, "level" => level}
      })
      when transition in ["opened", "escalated", "resolved"] and level in @levels do
    result(repo().transaction(fn -> deliver(uuid, transition, level) end))
  end

  def perform(%Oban.Job{args: %{"site_uuid" => site_uuid, "transition" => "held"} = args}) do
    result(repo().transaction(fn -> deliver_held(site_uuid, args["until"]) end))
  end

  def perform(_job), do: :ok

  defp result({:ok, _}), do: :ok
  defp result({:error, reason}), do: {:error, reason}

  defp deliver(uuid, transition, level) do
    with %Notice{site_uuid: site_uuid} <- repo().get(Notice, uuid),
         %Site{org_uuid: org_uuid} <- repo().get(Site, site_uuid),
         _ <- lock(org_uuid),
         %Notice{} = notice <-
           repo().one(from(n in Notice, where: n.uuid == ^uuid, lock: "FOR SHARE")),
         true <- current?(notice, transition, level),
         %Site{notices_mode: "allow", status: status} = site when status != "unlinked" <-
           repo().get(Site, site_uuid) do
      message = message(notice, transition, level)

      if sent_in_org(site.org_uuid, message.key) <
           Limits.config(:notice_notifications_per_org_hour, 100),
         do: send_all(site, message, recipients(site, notice, transition))
    end
  end

  # Still what this notice is about.
  defp current?(%Notice{state: "open", notified_level: level}, t, level)
       when t in ["opened", "escalated"],
       do: true

  defp current?(%Notice{state: "resolved", notified_level: level}, "resolved", level), do: true
  defp current?(_notice, _transition, _level), do: false

  defp deliver_held(site_uuid, until) do
    with %Site{org_uuid: org_uuid} <- repo().get(Site, site_uuid),
         _ <- lock(org_uuid),
         %Site{notices_mode: "allow", status: status} = site when status != "unlinked" <-
           repo().get(Site, site_uuid),
         # Still this hold: one released (or over) meanwhile says nothing.
         true <- still_held?(site, until) do
      host = AlertNotifyWorker.site_name(site)

      message = %{
        key: "held:#{site.uuid}:#{until}",
        action: @held_action,
        title: fn -> gettext("Site notices held") end,
        text: fn ->
          gettext(
            "%{site} sent more notices than its limit: for the next hour they are kept on its page and nobody is told.",
            site: host
          )
        end,
        icon: "hero-pause-circle",
        notice_uuid: nil,
        link: Routes.path("/admin/console/sites/#{site.uuid}/notices")
      }

      if sent_in_org(site.org_uuid, message.key) <
           Limits.config(:notice_notifications_per_org_hour, 100),
         do: send_all(site, message, recipients(site, nil, "held"))
    end
  end

  defp still_held?(%Site{notices_held_until: %DateTime{} = held}, until) when is_integer(until),
    do:
      DateTime.to_unix(held) == until and
        Notices.held?(%Site{notices_held_until: held}, DateTime.utc_now())

  defp still_held?(_site, _until), do: false

  defp lock(org_uuid) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_notices:" <> org_uuid
    ])
  end

  # ── what it says ──────────────────────────────────────────────────────

  defp message(notice, transition, level) do
    site = repo().get!(Site, notice.site_uuid)
    host = AlertNotifyWorker.site_name(site)
    # Cleaned inside the closures, so "[link removed]" is in the recipient's language.
    title = fn -> Notices.for_notification(notice.title, 120) end

    detail = fn ->
      case transition do
        "resolved" -> Notices.for_notification(notice.resolution_message)
        _ -> Notices.for_notification(notice.message)
      end
    end

    %{
      key: "#{notice.uuid}:#{transition}:#{level}",
      action:
        if(transition == "resolved",
          do: "console.notice_resolved_#{level}",
          else: "console.notice_#{level}"
        ),
      title: fn -> heading(level, transition) end,
      text: fn -> text(host, title.(), detail.(), transition) end,
      icon: icon(level, transition),
      notice_uuid: notice.uuid,
      link: Routes.path("/admin/console/sites/#{site.uuid}/notices") <> "#notice-" <> notice.uuid
    }
  end

  defp heading(_level, "resolved"), do: gettext("Site notice resolved")
  defp heading("critical", _), do: gettext("Critical site notice")
  defp heading("warning", _), do: gettext("Site warning")
  defp heading(_info, _), do: gettext("Site notice")

  defp text(host, title, detail, "resolved") do
    base = gettext("%{site} reports resolved: %{title}", site: host, title: title)
    if detail, do: base <> " — " <> detail, else: base
  end

  defp text(host, title, detail, _transition) do
    base = gettext("%{site} reports: %{title}", site: host, title: title)
    if detail, do: base <> " — " <> detail, else: base
  end

  defp icon(_level, "resolved"), do: "hero-check-circle"
  defp icon("critical", _), do: "hero-exclamation-octagon"
  defp icon("warning", _), do: "hero-exclamation-triangle"
  defp icon(_, _), do: "hero-information-circle"

  # ── who ───────────────────────────────────────────────────────────────

  defp recipients(site, notice, transition) do
    muted =
      repo().all(
        from(m in AlertMute,
          where: m.site_uuid == ^site.uuid and m.kind == "notices",
          select: m.user_uuid
        )
      )

    people =
      for %{membership: m, user: user} <- Orgs.members(site.org_uuid),
          :receive_alerts in Authz.grants(m.role),
          user.is_active != false,
          m.user_uuid not in muted,
          do: m.user_uuid

    if transition == "resolved", do: told(people, notice), else: people
  end

  # A resolve goes to the people told the incident opened (at any level).
  defp told(people, %Notice{uuid: uuid}) do
    repo().all(
      from(e in Entry,
        where: e.target_uuid in ^people and e.resource_type == "console_site",
        where: fragment("?->>'notice_uuid'", e.metadata) == ^uuid,
        where: e.action in ^for(l <- @levels, do: "console.notice_#{l}"),
        distinct: true,
        select: e.target_uuid
      )
    )
  end

  defp sent_in_org(org_uuid, key) do
    since = DateTime.utc_now() |> DateTime.add(-3_600, :second)

    repo().one(
      from(e in Entry,
        where: e.action in ^actions() and e.resource_type == "console_site",
        where: e.inserted_at >= ^since,
        where: fragment("?->>'org_uuid'", e.metadata) == ^org_uuid,
        where: fragment("?->>'notice_key'", e.metadata) != ^key,
        select: count(fragment("DISTINCT ?->>'notice_key'", e.metadata))
      )
    )
  end

  defp send_all(site, message, people) do
    people
    |> Enum.sort()
    |> Enum.each(fn user_uuid ->
      AlertNotifyWorker.lock_recipient(user_uuid)

      if not already_sent?(user_uuid, message.key) and
           AlertNotifyWorker.within_recipient_cap?(user_uuid),
         do: log(site, user_uuid, message)
    end)
  end

  defp already_sent?(user_uuid, key) do
    repo().exists?(
      from(e in Entry,
        where: e.target_uuid == ^user_uuid and e.resource_type == "console_site",
        where: fragment("?->>'notice_key'", e.metadata) == ^key
      )
    )
  end

  # A notice that couldn't be written raises, so the job rolls back and Oban retries it.
  defp log(site, user_uuid, message) do
    TeamNotices.in_recipient_locale(user_uuid, fn ->
      {:ok, _} =
        PhoenixKit.Activity.log(%{
          action: message.action,
          module: "console",
          mode: "auto",
          actor_uuid: nil,
          target_uuid: user_uuid,
          resource_type: "console_site",
          resource_uuid: site.uuid,
          metadata: %{
            "org_uuid" => site.org_uuid,
            "site_uuid" => site.uuid,
            "notice_uuid" => message.notice_uuid,
            "notice_key" => message.key,
            "notification_text" => message.text.(),
            "notification_title" => message.title.(),
            "notification_icon" => message.icon,
            "notification_link" => message.link,
            "notification_action" => gettext("Open the console")
          }
        })
    end)
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
