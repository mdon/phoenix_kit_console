defmodule PhoenixKitConsole.Web.SiteLive do
  @moduledoc """
  One site: its **Overview** (`/admin/console/sites/:id`, `:show`: state, live view and
  what PhoenixKit itself shares, `PhoenixKitConsole.Web.CoreOverview`), a page per module
  that shares something (`/m/:source`, `:source`: its report, asked of the site live, or its
  items as cards) and its **Settings** (`/settings`, `:settings`: details and key, accepting
  a restored installation, revoking the link, the "stopped checking in" alert), and its
  **Notices** (`/notices`, `:notices`: what the site reported with
  `PhoenixKit.ConsoleAgent.notify/2`, `PhoenixKitConsole.Notices`, and the controls over
  them). The sidebar holds the site's pages, so the page has no tabs of its own.

  Above every tab, a strip shows what needs attention now: the site stopped checking in,
  and its open critical and warning notices.

  A module's report (`PhoenixKitConsole.Renderers`) is asked of the site over its live
  socket (`Live.query/4`) when the page opens and whenever its form changes (`"filter"`).
  The last answer for the default period is kept, so it shows at once, with its time, until
  a fresh one arrives; a site that isn't connected yet is woken and asked again when it
  connects.

  A site outside the person's organisations doesn't open (back to the list). While the
  overview is open the page keeps the viewer lease (`PhoenixKitConsole.Live.want/2`, every
  45 s), which makes the site stream its values; the cards update as they arrive.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components
  import PhoenixKitConsole.Web.ItemCards
  import PhoenixKitConsole.Web.CoreOverview
  import PhoenixKitConsole.Web.NoticesTab

  alias PhoenixKit.ConsoleAgent.Crypto
  alias PhoenixKit.Notifications.{Channels, Prefs, Routing}
  alias PhoenixKit.Users.Auth

  alias PhoenixKitConsole.{
    Alerts,
    CheckIns,
    History,
    Identity,
    Items,
    Live,
    Notices,
    Renderers,
    Sites,
    Snapshots
  }

  alias PhoenixKitConsole.Web.{Context, GenericReport}

  @tick_ms 30_000
  # Renews the viewer lease (120 s) while the overview stays open.
  @live_ms 45_000
  # How long to wait for a report's answer before saying so.
  @answer_ms 20_000
  # While the site is live, its report is asked again this often.
  @report_refresh_ms 30_000
  @max_params 20

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     socket
     |> assign_clock()
     |> assign(
       user: Context.current_user(socket),
       zone: Context.time_zone(socket),
       site: nil,
       live_state: nil,
       live_timer: false,
       reload_pending: false,
       source: nil,
       report: nil,
       report_params: %{},
       report_data: nil,
       report_view: nil,
       report_generic?: false,
       report_at: nil,
       report_query: nil,
       report_fence: nil,
       report_error: nil,
       report_timer: nil,
       report_quiet: false,
       payload_note: nil,
       other_sources?: false,
       console_fingerprint: nil,
       history_key: nil,
       history_period: "24h",
       history_series: [],
       shared_kept: false,
       history_rows: 0,
       alerts: [],
       alert_prefs: nil,
       muted: false,
       notices_muted: false,
       notices: [],
       notice_prefs: nil,
       notices_full: false
     )}
  end

  @impl true
  def handle_params(%{"id" => id} = params, _uri, socket) do
    socket = if socket.assigns[:site_id] == id, do: socket, else: reset_report(socket)
    socket = assign(socket, site_id: id, source: params["source"])
    {:noreply, load(socket, :open)}
  end

  defp load(socket, mode \\ :refresh) do
    socket = Context.assign_site(socket, socket.assigns.site_id)

    case socket.assigns.site do
      nil ->
        reset_report(socket)

      site ->
        link = Sites.current_link(site)
        business = Context.can?(socket.assigns, :view_business)

        socket =
          socket
          |> assign(link: link, state: Sites.state(site), live_state: Live.link_state(link))
          |> assign(:shared_kept, site.status == "unlinked" and Sites.shared_data?(site.uuid))
          |> assign(:alerts, alert_strip_items(site))
          |> assign(:muted, Alerts.muted?(site.uuid, user_uuid(socket), "alerts"))
          |> assign(:notices_muted, Alerts.muted?(site.uuid, user_uuid(socket), "notices"))
          |> put_trail(site)

        socket = if mode == :open, do: want_live(socket), else: socket
        load_tab(socket, site, link, business)
    end
  end

  defp load_tab(%{assigns: %{live_action: :notices}} = socket, site, _link, _business) do
    socket
    |> reset_report()
    |> assign(:notices, Notices.list(site.uuid))
    |> assign(:notices_full, Notices.storage_full?(site))
    |> assign(:notice_prefs, notice_prefs(socket.assigns.user))
  end

  defp load_tab(%{assigns: %{live_action: :settings}} = socket, site, _link, _business) do
    socket
    |> reset_report()
    |> assign_alert_prefs()
    |> assign(:console_fingerprint, socket.assigns.console_fingerprint || console_fingerprint())
    |> assign(:history_rows, History.count(site.uuid))
  end

  defp load_tab(
         %{assigns: %{live_action: :source, source: source}} = socket,
         site,
         link,
         business
       ) do
    if site.status == "unlinked" or source not in Items.sources(link, business: business) do
      socket |> reset_report() |> push_navigate(to: Context.site_path(site))
    else
      report = Enum.find(Items.reports(link, business: business), &(&1.source == source))

      if report && link.status == "active" do
        open_report(socket, report)
      else
        items =
          site
          |> Items.for_site(link, business: business)
          |> Enum.filter(&(&1.source == source))
          |> custom_order(source)

        socket
        |> reset_report()
        |> assign(:items, with_history(items, site))
        |> drop_stale_chart()
      end
    end
  end

  defp load_tab(socket, site, link, business) do
    items = Items.for_site(site, link, business: business)

    socket
    |> reset_report()
    |> assign(:items, items |> Enum.filter(&(&1.source in [nil, "core"])) |> with_history(site))
    |> assign(:payload_note, link && link.payload_note)
    # Module items and reports have their own tabs: the overview isn't all the site shares.
    |> assign(:other_sources?, Items.sources(link, business: business) != [])
    |> drop_stale_chart()
  end

  # An open chart of a number the page no longer shows (the site was unlinked, the item
  # switched off, the viewer lost business access) closes: its ✕ would not reach it.
  # One still shown is read again, so it moves with the number and its sparkline.
  defp drop_stale_chart(%{assigns: %{history_key: key, items: items}} = socket)
       when is_binary(key) do
    if Enum.any?(items, &(&1.key == key and &1.kind == "stat")) do
      %{site: site, history_period: period} = socket.assigns
      assign(socket, :history_series, History.series(site.uuid, key, period))
    else
      assign(socket, history_key: nil, history_series: [])
    end
  end

  defp drop_stale_chart(socket), do: socket

  # The Custom tab (the host application's items) puts what needs attention first, then
  # the manifest's order.
  defp custom_order(items, "app") do
    Enum.sort_by(items, fn item ->
      case item.attention do
        "error" -> 0
        "warning" -> 1
        _ -> 2
      end
    end)
  end

  defp custom_order(items, _source), do: items

  # ── alerts and notices ─────────────────────────────────────────────────

  defp user_uuid(socket), do: socket.assigns.user && socket.assigns.user.uuid

  # What needs attention, above every tab: the site stopped checking in (unless the owners
  # switched that alert off), then its open critical and warning notices.
  defp alert_strip_items(%{status: "unlinked"}), do: []

  defp alert_strip_items(site) do
    stale =
      case site.alerts_enabled && Alerts.firing(site.uuid) do
        %{} = alert ->
          [%{uuid: alert.uuid, kind: :stale, level: "critical", since: alert.confirmed_at}]

        _ ->
          []
      end

    notices =
      for n <- Notices.open_attention([site.uuid]) do
        %{
          uuid: n.uuid,
          kind: :notice,
          level: n.level,
          title: n.title,
          since: n.first_at,
          href: Context.site_path(site, :notices) <> "#notice-" <> n.uuid
        }
      end

    stale ++ notices
  end

  # What this person gets for the "stopped checking in" alert: in-app, and each channel.
  defp assign_alert_prefs(socket) do
    assign(socket, :alert_prefs, prefs_for(socket.assigns.user, "console.site_stale"))
  end

  # The same, for each level of notices.
  defp notice_prefs(%{uuid: _} = user) do
    for level <- Enum.reverse(Notices.levels()),
        do: {level, prefs_for(user, "console.notice_" <> level)}
  end

  defp notice_prefs(_user), do: nil

  defp prefs_for(%{uuid: uuid}, action) do
    user = Auth.get_user(uuid)
    targets = user |> Routing.targets_for_action(action) |> Enum.map(&elem(&1, 0))

    %{
      in_app: Prefs.user_wants?(uuid, action),
      channels: for(ch <- Channels.shown(), do: {Channels.label(ch), ch in targets})
    }
  rescue
    _ -> %{in_app: true, channels: []}
  end

  defp prefs_for(_user, _action), do: nil

  # The last day of each number shown, for its sparkline (`item.history`).
  # The console's own key, as the site shows it ("Console key") when a link is confirmed.
  defp console_fingerprint do
    case Identity.fingerprint() do
      fingerprint when is_binary(fingerprint) -> fingerprint
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp with_history(items, site) do
    keys = for %{kind: "stat", key: key} <- items, do: key
    recent = History.recent(site.uuid, keys)
    Enum.map(items, &Map.put(&1, :history, Map.get(recent, &1.key, [])))
  end

  defp put_trail(socket, site) do
    case socket.assigns.live_action do
      :settings -> Context.site_trail(socket, site, gettext("Settings"))
      :source -> Context.site_trail(socket, site, Items.source_label(socket.assigns.source))
      :notices -> Context.site_trail(socket, site, gettext("Notices"))
      _ -> Context.site_trail(socket, site, nil)
    end
  end

  # Opening the overview asks for live values; the page renews it while open.
  # An unlinked site has no link to wake: nothing is asked of it (or written for it).
  defp want_live(%{assigns: %{site: %{status: "unlinked"}}} = socket), do: socket

  defp want_live(%{assigns: %{live_action: action, site: %{} = site}} = socket)
       when action in [:show, :source] do
    if connected?(socket) do
      state = Live.want(site, socket.assigns.user)
      socket = assign(socket, :live_state, state)

      if socket.assigns.live_timer do
        socket
      else
        Process.send_after(self(), :live_want, @live_ms)
        assign(socket, :live_timer, true)
      end
    else
      socket
    end
  end

  defp want_live(socket), do: socket

  # ── a module's report ──────────────────────────────────────────────────

  # Forget the old answer, its timer and any question still in flight together.
  defp reset_report(%{assigns: %{report: nil}} = socket), do: socket

  defp reset_report(socket) do
    socket
    |> cancel_refresh()
    |> assign(
      report: nil,
      report_view: nil,
      report_generic?: false,
      report_params: %{},
      report_data: nil,
      report_at: nil,
      report_query: nil,
      report_fence: nil,
      report_error: nil,
      report_quiet: false
    )
  end

  # Keep the filters and pending question only while the same report is shared.
  defp open_report(%{assigns: %{report: report}} = socket, report), do: socket

  defp open_report(socket, report) do
    view = Renderers.find(report.renderer)

    socket
    |> reset_report()
    |> assign(report: report, report_view: view || GenericReport, report_generic?: is_nil(view))
    |> show_kept()
    |> ask()
  end

  defp show_kept(%{assigns: %{report: report, report_view: view, site: site}} = socket) do
    with {data, at} <- Snapshots.report(site.uuid, report.key),
         {:ok, decoded} <- decode(view, data) do
      assign(socket, report_data: decoded, report_at: at)
    else
      _ -> socket
    end
  end

  defp ask(%{assigns: %{report: %{key: key}, site: site}} = socket) do
    if connected?(socket) do
      case Live.query(site, socket.assigns.user, key, socket.assigns.report_params) do
        {:ok, id} ->
          Process.send_after(self(), {:answer_timeout, id}, @answer_ms)

          assign(socket,
            report_query: id,
            report_fence:
              if(socket.assigns.live_state == :live, do: socket.assigns.link.live_fence),
            report_error: nil,
            report_quiet: false
          )

        {:error, _} ->
          assign(socket, report_query: nil, report_error: :unavailable)
      end
    else
      socket
    end
  end

  defp ask(socket), do: socket

  # A pending question belongs to one socket. A fast reconnect can replace it
  # without an intervening refresh ever seeing the site offline.
  defp reask(%{assigns: %{report_query: id, live_state: :live} = assigns} = socket)
       when is_binary(id) and assigns.report_fence != assigns.link.live_fence,
       do: ask(socket)

  defp reask(socket), do: socket

  defp answer(socket, {:ok, data}) do
    view = socket.assigns.report_view

    case view && decode(view, data) do
      {:ok, decoded} ->
        if socket.assigns.report_params == %{},
          do: Snapshots.store_report(socket.assigns.link, socket.assigns.report.key, data)

        socket
        |> assign(
          report_data: decoded,
          report_at: DateTime.utc_now(),
          report_query: nil,
          report_error: nil
        )
        |> schedule_refresh()

      _ when socket.assigns.report_quiet ->
        # A background refresh the console can't read keeps the report shown.
        socket |> assign(report_query: nil) |> schedule_refresh()

      _ ->
        assign(socket, report_query: nil, report_error: :version)
    end
  end

  # A background refresh that fails keeps the report shown and tries again later.
  defp answer(%{assigns: %{report_quiet: true}} = socket, {:error, _reason}),
    do: socket |> assign(report_query: nil) |> schedule_refresh()

  defp answer(socket, {:error, reason}),
    do: socket |> assign(report_query: nil, report_error: reason) |> schedule_refresh()

  # One timer at a time, tagged: a tick already sent by a timer that was replaced or
  # cancelled (a new answer, another site or period) finds a different tag and does nothing.
  defp schedule_refresh(socket) do
    socket = cancel_refresh(socket)
    tag = make_ref()
    timer = Process.send_after(self(), {:refresh_report, tag}, @report_refresh_ms)
    assign(socket, :report_timer, {timer, tag})
  end

  defp cancel_refresh(socket) do
    case socket.assigns[:report_timer] do
      {timer, _tag} -> Process.cancel_timer(timer)
      _ -> :ok
    end

    assign(socket, :report_timer, nil)
  end

  # A site's answer is untrusted: a renderer that can't read it must not take the page down.
  defp decode(view, data) do
    view.decode(data)
  rescue
    _ -> {:error, :version}
  end

  # What a report's form sent, as the next question: short strings only, a few of them.
  defp report_params(params) do
    params
    |> Enum.filter(fn {k, v} ->
      is_binary(k) and not String.starts_with?(k, "_") and byte_size(k) <= 40 and
        is_binary(v) and byte_size(v) <= 100
    end)
    |> Enum.reject(fn {_k, v} -> v == "" end)
    |> Enum.take(@max_params)
    |> Map.new()
  end

  @impl true
  def handle_info({:phoenix_kit_console, _event, %{site_uuid: uuid}}, socket) do
    case socket.assigns.site do
      %{uuid: ^uuid} -> {:noreply, schedule_reload(socket)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:phoenix_kit_console, _event, _payload}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket),
    do: {:noreply, socket |> assign(:reload_pending, false) |> load() |> reask()}

  def handle_info(
        {:phoenix_kit_console_answer, id, result},
        %{assigns: %{report_query: id}} = socket
      )
      when is_binary(id) do
    # A membership or manifest change can arrive before the debounced reload.
    socket = socket |> load() |> reask()

    if socket.assigns.report_query == id,
      do: {:noreply, answer(socket, result)},
      else: {:noreply, socket}
  end

  # Live: the report is asked again (same period), unless a question is still open.
  def handle_info({:refresh_report, tag}, %{assigns: %{report_timer: {_, tag}}} = socket) do
    socket = assign(socket, :report_timer, nil)

    case socket.assigns do
      %{live_action: :source, report: %{}, report_query: nil, live_state: :live} ->
        {:noreply, socket |> ask() |> assign(:report_quiet, true)}

      %{live_action: :source, report: %{}} ->
        {:noreply, schedule_refresh(socket)}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info(
        {:answer_timeout, id},
        %{assigns: %{report_query: id, report_quiet: true}} = socket
      ),
      do: {:noreply, socket |> assign(:report_query, nil) |> schedule_refresh()}

  # Live but no answer: say so, and try again later. Not live: the question stays open
  # and is asked again when the site connects (`reask/1`).
  def handle_info(
        {:answer_timeout, id},
        %{assigns: %{report_query: id, live_state: :live}} = socket
      ),
      do:
        {:noreply,
         socket |> assign(report_query: nil, report_error: :timeout) |> schedule_refresh()}

  def handle_info({:answer_timeout, id}, %{assigns: %{report_query: id}} = socket),
    do: {:noreply, assign(socket, report_error: :waiting)}

  def handle_info({:refresh_report, _stale_tag}, socket), do: {:noreply, socket}

  def handle_info(:live_want, socket),
    do: {:noreply, socket |> assign(:live_timer, false) |> want_live()}

  def handle_info(:clock, socket), do: {:noreply, tick_clock(socket)}

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, socket |> load() |> reask()}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  defp schedule_reload(%{assigns: %{reload_pending: true}} = socket), do: socket

  defp schedule_reload(socket) do
    Process.send_after(self(), :reload, 500)
    assign(socket, :reload_pending, true)
  end

  # Access lost (the page is on its way back to the console): nothing to act on.
  @impl true
  def handle_event(_event, _params, %{assigns: %{site: nil}} = socket), do: {:noreply, socket}

  def handle_event("revoke", _params, socket) do
    case Sites.revoke(socket.assigns.site, socket.assigns.user) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("The site's link is revoked. It stops reporting."))
         |> load()}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Only an owner can revoke a site."))}
    end
  end

  def handle_event("delete_shared", _params, socket) do
    message =
      case Sites.delete_shared(socket.assigns.site, socket.assigns.user) do
        :ok -> {:info, gettext("What this site shared is deleted.")}
        {:error, :forbidden} -> {:error, gettext("Only an owner can delete what a site shared.")}
        {:error, _} -> {:error, gettext("Revoke the site's link first.")}
      end

    {kind, text} = message
    {:noreply, socket |> put_flash(kind, text) |> load()}
  end

  def handle_event("accept", _params, socket) do
    message =
      case Sites.accept_installation(socket.assigns.site, socket.assigns.user) do
        :ok -> {:info, gettext("Accepted. The installation counts again from its next check-in.")}
        {:error, :forbidden} -> {:error, gettext("Only an owner can accept an installation.")}
        {:error, _} -> {:error, gettext("There is nothing to accept for this site now.")}
      end

    {kind, text} = message
    {:noreply, socket |> put_flash(kind, text) |> load()}
  end

  def handle_event("toggle_mute", _params, socket) do
    %{site: site, user: user, muted: muted} = socket.assigns

    # Only someone who receives alerts has anything to mute (an unmute always works).
    if muted or Context.can?(socket.assigns, :receive_alerts) do
      :ok = Alerts.set_muted(site, user, not muted, "alerts")

      text =
        if muted,
          do: gettext("You are told again when this site stops checking in."),
          else: gettext("You are no longer told when this site stops checking in.")

      {:noreply, socket |> put_flash(:info, text) |> load()}
    else
      {:noreply, put_flash(socket, :error, gettext("Only owners and operators receive alerts."))}
    end
  end

  def handle_event("send_test_alert", _params, socket) do
    message =
      case Alerts.send_test(socket.assigns.site, socket.assigns.user) do
        :ok ->
          {:info, gettext("Test alert sent. It arrives wherever your Site alerts go.")}

        {:error, :too_soon} ->
          {:error, gettext("A test alert was sent less than 10 minutes ago.")}

        {:error, :disabled} ->
          {:error, gettext("Alerts for this site are off, for everyone.")}

        {:error, :forbidden} ->
          {:error, gettext("Only owners and operators receive alerts.")}
      end

    {kind, text} = message
    {:noreply, put_flash(socket, kind, text)}
  end

  def handle_event("toggle_alerts", _params, socket) do
    site = socket.assigns.site

    case Alerts.set_enabled(site, socket.assigns.user, not site.alerts_enabled) do
      :ok ->
        text =
          if site.alerts_enabled,
            do: gettext("Alerts for this site are off, for everyone."),
            else: gettext("Alerts for this site are on.")

        {:noreply, socket |> put_flash(:info, text) |> load()}

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, gettext("Only an owner can switch alerts."))}
    end
  end

  def handle_event("toggle_notices_mute", _params, socket) do
    %{site: site, user: user, notices_muted: muted} = socket.assigns

    if muted or Context.can?(socket.assigns, :receive_alerts) do
      :ok = Alerts.set_muted(site, user, not muted, "notices")

      text =
        if muted,
          do: gettext("You get this site's notices again."),
          else: gettext("This site's notices are muted for you.")

      {:noreply, socket |> put_flash(:info, text) |> load()}
    else
      {:noreply, put_flash(socket, :error, gettext("Only owners and operators receive alerts."))}
    end
  end

  def handle_event("notices_settings", params, socket) do
    # Only the field that changed: the form sends both, and the other may be stale (another
    # owner changed it meanwhile).
    changes =
      case params["_target"] do
        ["mode"] -> [mode: params["mode"]]
        ["min_level"] -> [min_level: params["min_level"]]
        _ -> [mode: params["mode"], min_level: params["min_level"]]
      end
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    {:noreply, configure_notices(socket, changes, gettext("Saved."))}
  end

  def handle_event("release_notices", _params, socket),
    do:
      {:noreply,
       configure_notices(
         socket,
         [release: true],
         gettext("Released: new notices are told again.")
       )}

  def handle_event("dismiss_notice", %{"id" => id}, socket) do
    case Notices.dismiss(socket.assigns.site, id, socket.assigns.user) do
      :ok ->
        {:noreply, socket |> put_flash(:info, gettext("Notice dismissed.")) |> load()}

      {:error, :forbidden} ->
        {:noreply,
         put_flash(socket, :error, gettext("Only owners and operators can dismiss notices."))}

      {:error, :not_found} ->
        {:noreply, load(socket)}
    end
  end

  def handle_event("delete_notice", %{"id" => id}, socket) do
    case Notices.delete(socket.assigns.site, id, socket.assigns.user) do
      :ok ->
        {:noreply, socket |> put_flash(:info, gettext("Notice deleted.")) |> load()}

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, gettext("Only an owner can delete notices."))}
    end
  end

  def handle_event("delete_closed_notices", _params, socket) do
    case Notices.delete_closed(socket.assigns.site, socket.assigns.user) do
      {:ok, n} ->
        text = ngettext("Deleted %{count} closed notice.", "Deleted %{count} closed notices.", n)
        {:noreply, socket |> put_flash(:info, text) |> load()}

      {:error, :forbidden} ->
        {:noreply, put_flash(socket, :error, gettext("Only an owner can delete notices."))}
    end
  end

  def handle_event("filter", params, %{assigns: %{live_action: :source, report: %{}}} = socket) do
    {:noreply, socket |> assign(:report_params, report_params(params)) |> ask()}
  end

  def handle_event("retry_report", _params, %{assigns: %{report: %{}}} = socket),
    do: {:noreply, ask(socket)}

  # A number's history: only a key among the items this person sees (so a viewer can't ask
  # for a business number's history by name).
  def handle_event("history", %{"key" => key} = params, socket) do
    period = if params["period"] in History.periods(), do: params["period"], else: "24h"

    # The settings tab and a report tab load no items: nothing opens there.
    items = Map.get(socket.assigns, :items) || []
    visible? = Enum.any?(items, &(&1.key == key and &1.kind == "stat"))

    cond do
      not visible? ->
        {:noreply, socket}

      # The card's sparkline or the chart's ✕ again: close it.
      is_nil(params["period"]) and socket.assigns.history_key == key ->
        {:noreply, assign(socket, history_key: nil, history_series: [])}

      true ->
        {:noreply,
         assign(socket,
           history_key: key,
           history_period: period,
           history_series: History.series(socket.assigns.site.uuid, key, period)
         )}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp configure_notices(socket, changes, ok_text) do
    case Notices.configure(socket.assigns.site, socket.assigns.user, changes) do
      :ok -> socket |> put_flash(:info, ok_text) |> load()
      {:error, :forbidden} -> put_flash(socket, :error, gettext("Only an owner can change this."))
      {:error, :invalid} -> socket
    end
  end

  @impl true
  def render(%{site: nil} = assigns), do: ~H""

  def render(%{live_action: :settings} = assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6" id={"site-#{@site.uuid}"}>
      <div class="w-full max-w-2xl mx-auto space-y-6">
        <.state_alerts
        state={@state}
        site={@site}
        zone={@zone}
        shared_kept={@shared_kept}
        can_manage={Context.can?(assigns, :manage_sites)}
      />
        <.alert_strip alerts={@alerts} now={@now} zone={@zone} />
        <.settings_tab
          site={@site}
          link={@link}
          state={@state}
          zone={@zone}
          can_manage={Context.can?(assigns, :manage_sites)}
          console_fingerprint={@console_fingerprint}
          history_rows={@history_rows}
        />
        <.alerts_panel
          :if={@site.status != "unlinked"}
          site={@site}
          prefs={@alert_prefs}
          muted={@muted}
          can_receive={Context.can?(assigns, :receive_alerts)}
          can_manage={Context.can?(assigns, :manage_alerts)}
        />
      </div>
    </div>
    """
  end

  def render(%{live_action: :notices} = assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-4" id={"site-#{@site.uuid}"}>
      <.summary site={@site} state={@state} live_state={@live_state} now={@now} zone={@zone} />
      <.state_alerts
        state={@state}
        site={@site}
        zone={@zone}
        shared_kept={@shared_kept}
        can_manage={Context.can?(assigns, :manage_sites)}
      />
      <.alert_strip alerts={@alerts} now={@now} zone={@zone} />
      <.notices_tab
        site={@site}
        notices={@notices}
        now={@now}
        zone={@zone}
        full={@notices_full}
        prefs={@notice_prefs}
        muted={@notices_muted}
        can_receive={Context.can?(assigns, :receive_alerts)}
        can_manage={Context.can?(assigns, :manage_alerts)}
      />
    </div>
    """
  end

  def render(%{live_action: :source} = assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-4" id={"site-#{@site.uuid}"}>
      <.summary site={@site} state={@state} live_state={@live_state} now={@now} zone={@zone} />
      <.state_alerts
        state={@state}
        site={@site}
        zone={@zone}
        shared_kept={@shared_kept}
        can_manage={Context.can?(assigns, :manage_sites)}
      />
      <.alert_strip alerts={@alerts} now={@now} zone={@zone} />
      <.stale_banner :if={@state == :stale} site={@site} now={@now} zone={@zone} />

      <%= cond do %>
        <% @report && @report_view -> %>
          <div
            :if={@report_generic?}
            class="flex items-start gap-3 rounded-lg border border-info/30 bg-info/5 px-4 py-3 text-sm"
            id="report-plain-note"
          >
            <.icon name="hero-information-circle" class="w-5 h-5 shrink-0 text-info" />
            <span>
              {gettext(
                "A plain view of what the site sends. Install the %{module} module on this console for its full report, with periods to choose and proper charts. It doesn't need to be switched on here.",
                module: Items.source_label(@source)
              )}
            </span>
          </div>
          <.report_status
            at={@report_at}
            asking={not is_nil(@report_query) and is_nil(@report_error) and not @report_quiet}
            error={@report_error}
            live_state={@live_state}
            now={@now} zone={@zone}
          />
          <.render_report
            :if={@report_data}
            view={@report_view}
            report={@report_data}
            loading={not is_nil(@report_query) and is_nil(@report_error) and not @report_quiet}
          />
          <div
            :if={!@report_data}
            class="rounded-xl border border-dashed border-base-300 p-10 text-center text-sm text-base-content/60"
            id="report-waiting"
          >
            <span :if={is_nil(@report_error) or @report_error == :waiting} class="loading loading-spinner loading-md mb-2"></span>
            <p>{waiting_text(@live_state, @report_error)}</p>
          </div>
        <% true -> %>
          <.history_chart
            :if={@history_key}
            key={@history_key}
            period={@history_period}
            series={@history_series}
            items={@items}
          />
          <.item_cards
            items={@items}
            now={@now}
            zone={@zone}
            headings={false}
            stale={@state == :stale}
          />
      <% end %>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-4" id={"site-#{@site.uuid}"}>
      <.summary site={@site} state={@state} live_state={@live_state} now={@now} zone={@zone} />

      <.state_alerts
        state={@state}
        site={@site}
        zone={@zone}
        shared_kept={@shared_kept}
        can_manage={Context.can?(assigns, :manage_sites)}
      />

      <.alert_strip alerts={@alerts} now={@now} zone={@zone} />
      <.stale_banner :if={@state == :stale} site={@site} now={@now} zone={@zone} />

      <p :if={@live_state == :unreachable} class="text-sm text-base-content/70" id="live-unreachable">
        {gettext(
          "The console can't start live view for this site itself: its address isn't https, or wake-up calls get no answer (a firewall, a private network, a password in front of it, or the site is paused). It still goes live at its next check-in, within a few minutes. To make it instant, the site's admin can turn on \"Always stay connected\" in its Settings → Console."
        )}
      </p>

      <.empty_state
        :if={@items == [] and @state != :unlinked and not @other_sources?}
        icon="hero-squares-2x2"
        title={gettext("Nothing shared yet")}
        description={
          gettext(
            "The site only sends a heartbeat until its admin switches items on, in the site's Settings → Console."
          )
        }
      />
      <p
        :if={@items == [] and @state != :unlinked and @other_sources?}
        class="text-sm text-base-content/70"
        id="overview-other-tabs"
      >
        {gettext(
          "The site shares nothing from PhoenixKit itself. What it shares is under its module tabs."
        )}
      </p>
      <.payload_note :if={@state != :unlinked} note={@payload_note} />
      <.history_chart
        :if={@history_key}
        key={@history_key}
        period={@history_period}
        series={@history_series}
        items={@items}
      />
      <.core_overview :if={@items != []} items={@items} now={@now} zone={@zone} site={@site} />
    </div>
    """
  end

  attr(:alerts, :list, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  # What needs attention now, above every tab: the site stopped checking in, and its open
  # critical and warning notices (the site's own words, plain text, under its host).
  defp alert_strip(%{alerts: []} = assigns), do: ~H""

  defp alert_strip(assigns) do
    ~H"""
    <div class="flex flex-col gap-2" id="alert-strip" role="status">
      <div
        :for={alert <- @alerts}
        class={[
          "flex flex-wrap items-center gap-x-3 gap-y-1 rounded-lg border px-4 py-2 text-sm",
          if(alert.level == "critical",
            do: "border-error/40 bg-error/5",
            else: "border-warning/40 bg-warning/5"
          )
        ]}
        id={"alert-" <> alert.uuid}
      >
        <.icon
          name={if(alert.kind == :stale, do: "hero-signal-slash", else: "hero-bell-alert")}
          class={"w-5 h-5 shrink-0 " <> if(alert.level == "critical", do: "text-error", else: "text-warning")}
        />
        <span class="font-semibold break-words min-w-0">
          {if(alert.kind == :stale, do: gettext("Site stopped checking in"), else: alert.title)}
        </span>
        <.level_badge :if={alert.kind == :notice} level={alert.level} />
        <span :if={alert.kind == :notice} class="text-xs text-base-content/60">
          {gettext("reported by the site")}
        </span>
        <span class="text-xs text-base-content/70 [&_time]:pointer-events-none">
          {gettext("since")} <.ago datetime={alert.since} now={@now} zone={@zone} />
        </span>
        <a :if={alert[:href]} href={alert.href} class="link link-hover text-xs ml-auto">
          {gettext("Show")}
        </a>
      </div>
    </div>
    """
  end

  attr(:site, :map, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  defp stale_banner(assigns) do
    ~H"""
    <div class="alert alert-warning text-sm [&_time]:pointer-events-none" id="stale-banner" role="status">
      <.icon name="hero-signal-slash" class="w-5 h-5" />
      <span>
        {gettext("Site stopped checking in. Last seen")}
        <.ago datetime={@site.last_seen_at} now={@now} zone={@zone} />.
        {gettext("Values below may be out of date.")}
      </span>
    </div>
    """
  end

  attr(:site, :map, required: true)
  attr(:prefs, :map, default: nil)
  attr(:muted, :boolean, default: false)
  attr(:can_receive, :boolean, default: false)
  attr(:can_manage, :boolean, default: false)

  # Who gets this site's alerts, and how: this person's channels, mute, a test, and the
  # owners' switch.
  defp alerts_panel(assigns) do
    ~H"""
    <details class="collapse collapse-arrow rounded-xl border border-base-300 bg-base-100" id="alerts-panel">
      <summary class="collapse-title font-semibold flex items-center gap-2">
        <.icon name="hero-bell" class="w-5 h-5" /> {gettext("Alerts")}
        <span :if={not @site.alerts_enabled} class="badge badge-ghost badge-sm">{gettext("off")}</span>
        <span :if={@site.alerts_enabled and @muted} class="badge badge-ghost badge-sm">{gettext("muted")}</span>
      </summary>
      <div class="collapse-content flex flex-col gap-3 text-sm">
        <p class="text-base-content/70">
          {gettext(
            "Owners and operators are told when the site stops checking in, and when it is back. Viewers aren't. What the site reports itself is on its Notices tab."
          )}
        </p>
        <p :if={not @site.alerts_enabled} class="text-warning" id="alerts-off-note">
          {gettext("An owner switched this site's alerts off: nobody is told.")}
        </p>

        <div :if={@can_receive and @prefs} class="flex flex-wrap items-center gap-2" id="alert-channels">
          <span>{gettext("You get these alerts:")}</span>
          <span class={["badge badge-sm", if(@prefs.in_app, do: "badge-success", else: "badge-ghost")]}>
            {gettext("in the console")} {if(@prefs.in_app, do: "✓", else: "✗")}
          </span>
          <span
            :for={{label, on} <- @prefs.channels}
            class={["badge badge-sm", if(on, do: "badge-success", else: "badge-ghost")]}
          >
            {label} {if(on, do: "✓", else: "✗")}
          </span>
          <a href={PhoenixKit.Utils.Routes.path("/admin/notifications/settings")} class="link text-xs">
            {gettext("Notification settings")}
          </a>
        </div>
        <p :if={@can_receive and @prefs} class="text-xs text-base-content/60">
          {gettext(
            "Email, Telegram and other channels send this alert only once you turn them on for Console → Site alerts in your notification settings."
          )}
        </p>
        <p :if={not @can_receive} class="text-base-content/60">
          {gettext("As a viewer you don't receive this site's alerts.")}
        </p>

        <div class="flex flex-wrap gap-2">
          <button
            :if={@can_receive}
            type="button"
            phx-click="toggle_mute"
            class="btn btn-sm btn-outline"
            id="alerts-mute"
          >
            {if(@muted, do: gettext("Unmute this alert"), else: gettext("Mute this alert"))}
          </button>
          <button
            :if={@can_receive and @site.alerts_enabled}
            type="button"
            phx-click="send_test_alert"
            class="btn btn-sm btn-outline"
            id="alerts-test"
          >
            {gettext("Send test alert")}
          </button>
          <button
            :if={@can_manage}
            type="button"
            phx-click="toggle_alerts"
            class={["btn btn-sm ml-auto", if(@site.alerts_enabled, do: "btn-ghost", else: "btn-primary")]}
            id="alerts-switch"
          >
            {if(@site.alerts_enabled,
              do: gettext("Switch alerts off for everyone"),
              else: gettext("Switch alerts on")
            )}
          </button>
        </div>
      </div>
    </details>
    """
  end

  attr(:note, :string, default: nil)

  # What the last check-in's payload came to, when not everything was stored.
  defp payload_note(%{note: nil} = assigns), do: ~H""

  defp payload_note(assigns) do
    assigns = assign(assigns, :text, payload_note_text(assigns.note))

    ~H"""
    <div class="alert alert-warning text-sm" id="payload-note" role="status">
      <span class="hero-exclamation-triangle w-5 h-5"></span>
      <span>{@text}</span>
    </div>
    """
  end

  defp payload_note_text("deferred:" <> n) do
    count = String.to_integer(n)

    ngettext(
      "The site's last check-in sent more than this console stores at once: %{count} item was left for later. The site sends it again with its next update, which for an hourly or daily item can take up to an hour or a day.",
      "The site's last check-in sent more than this console stores at once: %{count} items were left for later. The site sends them again with their next update, which for hourly or daily items can take up to an hour or a day.",
      count
    )
  end

  # Not a fault of the site's list: the console doesn't hold the one the site has (a
  # restored database, a list refused earlier), and the site sends it next time.
  defp payload_note_text("manifest_refused:needed"),
    do:
      gettext(
        "The console is waiting for the site's list of shared items, which the site sends with its next check-in. Until then nothing it shares is updated."
      )

  defp payload_note_text("manifest_refused:" <> _),
    do:
      gettext(
        "The console refused the site's list of shared items (too many, or not well formed), so nothing it shares is updated. Its admin can switch some items off in the site's Settings → Console."
      )

  defp payload_note_text("failed:" <> _),
    do:
      gettext(
        "The console couldn't store what the site's last check-in shared. The site sends it again with its next update, which for hourly or daily items can take up to an hour or a day."
      )

  defp payload_note_text(_), do: nil

  attr(:key, :string, required: true)
  attr(:period, :string, required: true)
  attr(:series, :list, required: true)
  attr(:items, :list, required: true)

  defp history_chart(assigns) do
    item = Enum.find(assigns.items, &(&1.key == assigns.key))
    assigns = assign(assigns, title: item && item.title, unit: item && item.unit)

    ~H"""
    <div class="rounded-xl border border-base-300 bg-base-100 p-4 flex flex-col gap-3" id="history-chart">
      <div class="flex items-center gap-2 flex-wrap">
        <h3 class="font-semibold">{@title}</h3>
        <div class="join ml-auto">
          <button
            :for={period <- PhoenixKitConsole.History.periods()}
            type="button"
            class={["join-item btn btn-xs", period == @period && "btn-active"]}
            phx-click="history"
            phx-value-key={@key}
            phx-value-period={period}
          >
            {period_label(period)}
          </button>
        </div>
        <button type="button" class="btn btn-ghost btn-xs btn-square" phx-click="history" phx-value-key={@key} aria-label={gettext("Close")}>
          <span class="hero-x-mark w-4 h-4"></span>
        </button>
      </div>
      <p :if={length(@series) < 2} class="text-sm text-base-content/60">
        {gettext("No history for this period yet: the console keeps a number from the site's check-ins once it changes.")}
      </p>
      <div :if={length(@series) >= 2} class="flex gap-2">
        <div class="flex flex-col justify-between text-xs text-base-content/60 tabular-nums text-right">
          <span>{format(Enum.max(Enum.map(@series, &elem(&1, 1))))}</span>
          <span>{format(Enum.min(Enum.map(@series, &elem(&1, 1))))}</span>
        </div>
        <.line_chart
          id={"history-#{@key}"}
          data={@series}
          step={true}
          height={160}
          class="text-primary flex-1"
          aria_label={@title}
        />
      </div>
    </div>
    """
  end

  defp period_label("24h"), do: gettext("24 h")
  defp period_label("7d"), do: gettext("7 days")
  defp period_label("30d"), do: gettext("30 days")
  defp period_label("1y"), do: gettext("Year")

  attr(:site, :map, required: true)
  attr(:state, :atom, required: true)
  attr(:live_state, :atom, default: nil)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  defp summary(assigns) do
    assigns =
      assign(assigns,
        delay: CheckIns.default_delay(),
        mode: mode(assigns.state, assigns.live_state)
      )

    ~H"""
    <div
      class="flex items-center gap-x-4 gap-y-2 flex-wrap min-w-0 rounded-xl border border-base-300 bg-base-100 px-4 py-3"
      id="site-summary"
      data-mode={@mode}
    >
      <div
        class="tooltip tooltip-bottom flex items-center gap-2 min-w-0 cursor-help text-left before:max-w-xs before:whitespace-normal"
        data-tip={mode_tip(@mode, @delay)}
        id="site-status"
      >
        <span class="relative flex h-3 w-3 shrink-0">
          <span :if={@mode == :live} class="absolute inline-flex h-full w-full animate-ping rounded-full bg-success opacity-60"></span>
          <span class={["relative inline-flex h-3 w-3 rounded-full", dot_class(@mode)]}></span>
        </span>
        <span class="font-semibold">{mode_title(@mode, @state)}</span>
        <span class="text-sm text-base-content/70 [&_time]:pointer-events-none">
          <.mode_detail mode={@mode} site={@site} delay={@delay} now={@now} zone={@zone} />
        </span>
      </div>

      <div class="flex items-center gap-3 ml-auto text-xs text-base-content/60 min-w-0">
        <a href={@site.url} target="_blank" rel="noopener" class="font-mono link link-hover truncate">
          {@site.url}
        </a>
        <span>PhoenixKit {@site.phoenix_kit_version || "—"}</span>
      </div>
    </div>
    """
  end

  # What the line at the top says: live, about to be, or only checking in (or not).
  defp mode(:online, :live), do: :live
  defp mode(:online, live) when live in [:connecting, :unreachable], do: :connecting
  defp mode(:online, _live), do: :checking_in
  # An open live connection is the newest sign of life, whatever the last check-in says.
  defp mode(:stale, :live), do: :live
  defp mode(:stale, _live), do: :silent
  defp mode(_state, _live), do: :other

  defp mode_tip(:live, _delay),
    do:
      gettext(
        "While someone has this site open here, it keeps a direct connection to the console and sends changes within a few seconds. The connection closes a couple of minutes after the last viewer leaves."
      )

  defp mode_tip(:connecting, delay),
    do:
      gettext(
        "The site checks in about every %{n} seconds. Live updates start once it opens a direct connection: within seconds if the console can reach it, otherwise at its next check-in.",
        n: delay
      )

  defp mode_tip(:checking_in, delay),
    do:
      gettext(
        "The site checks in with the console about every %{n} seconds; the figures here update then.",
        n: delay
      )

  defp mode_tip(:silent, delay),
    do:
      gettext(
        "No check-in has arrived for a while (they come about every %{n} seconds).",
        n: delay
      )

  defp mode_tip(_mode, _delay), do: ""

  defp dot_class(:live), do: "bg-success"
  defp dot_class(:connecting), do: "bg-info"
  defp dot_class(:checking_in), do: "bg-success/60"
  defp dot_class(:silent), do: "bg-warning"
  defp dot_class(_), do: "bg-base-300"

  defp mode_title(:live, _state), do: gettext("Live")
  defp mode_title(:connecting, _state), do: gettext("Online, connecting live…")
  defp mode_title(:checking_in, _state), do: gettext("Online")
  defp mode_title(:silent, _state), do: gettext("Not checking in")
  defp mode_title(_mode, state), do: state_label(state)

  attr(:mode, :atom, required: true)
  attr(:site, :map, required: true)
  attr(:delay, :integer, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  defp mode_detail(%{mode: :live} = assigns) do
    ~H"""
    {gettext("changes arrive within a few seconds")}
    """
  end

  defp mode_detail(%{mode: :connecting} = assigns) do
    ~H"""
    {gettext("showing the last check-in,")} <.ago datetime={@site.last_seen_at} now={@now} zone={@zone} />
    """
  end

  defp mode_detail(%{mode: :checking_in} = assigns) do
    ~H"""
    {gettext("updates about every %{n} s", n: @delay)} ·
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} zone={@zone} />
    """
  end

  defp mode_detail(%{mode: :silent} = assigns) do
    ~H"""
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} zone={@zone} /> ·
    {gettext("the site may be down, or unable to reach the console")}
    """
  end

  defp mode_detail(%{site: %{last_seen_at: nil}} = assigns),
    do: ~H|{gettext("No check-in yet")}|

  defp mode_detail(assigns) do
    ~H"""
    {gettext("last check-in")} <.ago datetime={@site.last_seen_at} now={@now} zone={@zone} />
    """
  end

  attr(:view, :atom, required: true)
  attr(:report, :map, required: true)
  attr(:loading, :boolean, default: false)

  defp render_report(assigns), do: assigns.view.report(assigns)

  attr(:at, :any, default: nil)
  attr(:asking, :boolean, default: false)
  attr(:error, :any, default: nil)
  attr(:live_state, :atom, default: nil)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  defp report_status(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60" id="report-status">
      <span :if={@at && @live_state != :live} class="[&_time]:pointer-events-none">
        {gettext("Report from")} <.ago datetime={@at} now={@now} zone={@zone} />
      </span>
      <span :if={@asking and @at} class="flex items-center gap-1">
        <span class="loading loading-spinner loading-xs"></span> {gettext("Asking the site…")}
      </span>
      <span :if={@error && @at} class="text-warning flex items-center gap-2">
        {error_text(@error)}
        <button type="button" phx-click="retry_report" class="link">{gettext("Try again")}</button>
      </span>
    </div>
    """
  end

  defp waiting_text(_live, nil), do: gettext("Asking the site for its report…")

  defp waiting_text(:unreachable, :waiting),
    do:
      gettext(
        "Waiting for the site to connect. It does at its next check-in, within a few minutes, and the report appears then."
      )

  defp waiting_text(_live, :waiting), do: gettext("Waiting for the site to connect…")
  defp waiting_text(_live, error), do: error_text(error)

  defp error_text(reason) when reason in [:timeout, "timeout"],
    do: gettext("The site didn't answer in time.")

  defp error_text(:waiting), do: gettext("Waiting for the site to connect.")
  defp error_text(:unavailable), do: gettext("The site's link isn't active.")

  defp error_text(:version),
    do: gettext("The site sent a report this console can't read (a different version).")

  defp error_text("not_shared"), do: gettext("The site doesn't share this report now.")
  defp error_text("busy"), do: gettext("The site is busy with other questions.")
  defp error_text("too_large"), do: gettext("The site's answer was too large.")
  defp error_text(_), do: gettext("The site couldn't make the report.")

  attr(:state, :atom, required: true)
  attr(:site, :map, required: true)
  attr(:zone, :string, default: nil)
  attr(:shared_kept, :boolean, default: false)
  attr(:can_manage, :boolean, default: false)

  defp state_alerts(assigns) do
    ~H"""
    <div :if={@state == :unlinked} class="alert text-sm" id="site-unlinked">
      <.icon name="hero-no-symbol" class="w-5 h-5" />
      <span :if={@shared_kept}>
        {gettext(
          "Unlinked since %{date}: its link was revoked here, or the site removed it. It no longer reports. What it shared is kept until an owner deletes it. Its admin can link it again from the site's Settings → Console.",
          date: exact_time(@site.unlinked_at, @zone, seconds: false)
        )}
      </span>
      <span :if={not @shared_kept}>
        {gettext(
          "Unlinked since %{date}: its link was revoked here, or the site removed it. It no longer reports, and what it shared is gone. Its admin can link it again from the site's Settings → Console.",
          date: exact_time(@site.unlinked_at, @zone, seconds: false)
        )}
      </span>
      <button
        :if={@shared_kept and @can_manage}
        type="button"
        phx-click="delete_shared"
        class="btn btn-sm btn-error btn-outline"
        id="site-delete-shared"
        {confirm_attrs(
          gettext("Its snapshots and history are deleted for good."),
          title: gettext("Delete what this site shared?"),
          label: gettext("Delete"),
          danger: true
        )}
      >
        {gettext("Delete what this site shared")}
      </button>
    </div>
    <div :if={@state == :forked} class="alert alert-error text-sm" id="site-forked">
      <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
      <span>
        {gettext(
          "Two installations of this site checked in with the same link: its database was probably copied to another server (staging made from production). Nothing from it counts until you decide. First find the other installation and stop it, or switch its console link off, so it can't link again. Then revoke the link in Settings and link the copy you keep again. Revoking removes what this console kept for the site: its snapshots and history."
        )}
      </span>
    </div>
    <div :if={@state == :quarantined} class="alert alert-warning text-sm" id="site-quarantined">
      <.icon name="hero-arrow-uturn-left" class="w-5 h-5" />
      <span>
        {gettext(
          "This site came back with an older state, as after a restore from backup (or a copy of a server that is gone). If you know why, accept the installation in Settings and it counts again."
        )}
      </span>
    </div>
    """
  end

  attr(:site, :map, required: true)
  attr(:link, :map, default: nil)
  attr(:state, :atom, required: true)
  attr(:zone, :string, default: nil)
  attr(:can_manage, :boolean, required: true)
  attr(:console_fingerprint, :string, default: nil)
  attr(:history_rows, :integer, default: 0)

  defp settings_tab(assigns) do
    ~H"""
    <div class="space-y-6" id="site-settings">
      <.form_section title={gettext("Details")} body_class="space-y-3">
        <dl class="grid grid-cols-[max-content_1fr] gap-x-6 gap-y-2 text-sm">
          <dt class="text-base-content/60">{gettext("Name")}</dt>
          <dd class="wrap-anywhere">{@site.name}</dd>
          <dt class="text-base-content/60">{gettext("Address")}</dt>
          <dd class="break-all">{@site.url}</dd>
          <dt class="text-base-content/60">{gettext("Status")}</dt>
          <dd><.state_badge state={@state} /></dd>
          <dt class="text-base-content/60">PhoenixKit</dt>
          <dd>{@site.phoenix_kit_version || "—"}</dd>
          <dt class="text-base-content/60">{gettext("Linked")}</dt>
          <dd>{exact_time(@link && @link.activated_at, @zone, seconds: false)}</dd>
          <dt class="text-base-content/60">{gettext("Site key")}</dt>
          <dd class="font-mono text-xs break-all">{fingerprint(@link && @link.public_key)}</dd>
          <dt class="text-base-content/60">{gettext("Console key")}</dt>
          <dd class="font-mono text-xs break-all" id="console-key-fingerprint">
            {@console_fingerprint || "—"}
          </dd>
          <dt class="text-base-content/60">{gettext("History points")}</dt>
          <dd id="site-history-rows">{@history_rows}</dd>
        </dl>
        <p class="text-xs text-base-content/60">
          {gettext(
            "The site shows both key fingerprints on its Console settings page; they match these."
          )}
        </p>
        <p class="text-xs text-base-content/60">
          {gettext(
            "The site's name and what it shares are set on the site itself, in its Settings → Console."
          )}
        </p>
      </.form_section>

      <.form_section
        :if={@can_manage and @state == :quarantined}
        title={gettext("Restored installation")}
        icon="hero-arrow-uturn-left"
        body_class="space-y-3"
      >
        <p class="text-sm text-base-content/70">
          {gettext("Accept it if you know why the site came back with an older state.")}
        </p>
        <div>
          <button type="button" phx-click="accept" class="btn btn-sm btn-primary" id="site-accept">
            {gettext("Accept this installation")}
          </button>
        </div>
      </.form_section>

      <.form_section
        :if={@can_manage and @site.status != "unlinked"}
        title={gettext("Revoke the link")}
        icon="hero-no-symbol"
        class="border border-error/30"
        body_class="space-y-3"
      >
        <p class="text-sm text-base-content/70">
          {gettext(
            "The site stops reporting to this console and the console forgets what it shared. Its admin can link it again later."
          )}
        </p>
        <div>
          <button
            type="button"
            phx-click="revoke"
            class="btn btn-sm btn-error btn-outline"
            id="site-revoke"
            {confirm_attrs(
              gettext("It stops reporting until its admin links it again."),
              title: gettext("Revoke this site's link?"),
              label: gettext("Revoke link"),
              danger: true
            )}
          >
            {gettext("Revoke link")}
          </button>
        </div>
      </.form_section>
    </div>
    """
  end

  defp fingerprint(nil), do: "—"

  defp fingerprint(key) do
    case Crypto.decode_public_key(key) do
      {:ok, bin} -> Crypto.fingerprint(bin)
      :error -> "—"
    end
  end
end
