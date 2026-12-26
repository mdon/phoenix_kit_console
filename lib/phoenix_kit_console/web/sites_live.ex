defmodule PhoenixKitConsole.Web.SitesLive do
  @moduledoc """
  The console's landing page (`/admin/console`): one card per site the person sees, the
  way Publishing shows its groups, and a card to add another. Each card opens the site; the
  sidebar lists the same sites, each with its Overview, Team and Settings.

  Invitations for the person's confirmed email are listed at the top, each with Accept and
  Decline; nothing joins until they accept (opening the console, a site's address or a
  Team page joins nothing).

  Someone in more than one organisation sees the cards under each organisation's name, with
  a link to its Team page; a team organisation with no site yet still shows, so its people
  can be managed before the first site joins. Unlinked sites (revoked, or forgotten by the
  site) are listed under their organisation, collapsed and read-only. A New organisation
  button starts a team organisation without linking a site first.
  The page follows the organisations' events (a check-in, a new site) and re-reads every
  30 seconds, so "online" turns into "not checking in" on its own.
  """
  use PhoenixKitWeb, :live_view
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components
  import PhoenixKitConsole.Web.NoticesTab, only: [level_badge: 1]

  alias PhoenixKitConsole.{AlertNotifyWorker, Events, Items, Notices, Orgs, Sites}
  alias PhoenixKitConsole.Web.Context

  @tick_ms 30_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     socket
     |> assign(
       user: Context.current_user(socket),
       zone: Context.time_zone(socket),
       groups: [],
       orgs: [],
       invites: [],
       open_notices: [],
       reload_pending: false
     )
     |> Context.trail(:landing)
     |> assign_clock()
     |> load()}
  end

  defp load(%{assigns: %{user: nil}} = socket),
    do: assign(socket, groups: [], orgs: [], invites: [], open_notices: [])

  defp load(socket) do
    user = socket.assigns.user
    Orgs.ensure_personal_org(user)
    orgs = Orgs.list_for_user(user)
    socket = subscribe(socket, orgs)

    listed = Sites.list_for_user(user)
    uuids = Enum.map(listed, & &1.site.uuid)
    # Confirmed alerts only (a red snapshot alone is the attention dot), and none of a site
    # the person muted. Open notices count whatever the mute (it mutes notifications only).
    firing = PhoenixKitConsole.Alerts.firing_counts(uuids)
    muted = PhoenixKitConsole.Alerts.muted_sites(user.uuid, uuids)
    open_notices = Notices.open_counts(uuids)

    cards =
      Enum.map(listed, fn %{site: site, org: org, role: role} ->
        business = Context.can?(%{role: role}, :view_business)

        %{
          site: site,
          org: org,
          state: Sites.state(site),
          attention: List.wrap(Items.attention(site, business: business)),
          alerts:
            if(MapSet.member?(muted, site.uuid), do: 0, else: Map.get(firing, site.uuid, 0)),
          notices: Map.get(open_notices, site.uuid)
        }
      end)

    by_org = Enum.group_by(cards, & &1.org.uuid)

    # One group per organisation, in the order of `Orgs.list_for_user/1` (personal first). A
    # team organisation shows even with no site yet, so its Team page can be reached; an
    # empty personal one only when it has unlinked sites to show.
    unlinked = Sites.list_unlinked_by_org(Enum.map(orgs, fn {org, _} -> org.uuid end))

    groups =
      Enum.flat_map(orgs, fn {org, role} ->
        cards = Map.get(by_org, org.uuid, [])
        {gone, gone_total} = Map.get(unlinked, org.uuid, {[], 0})

        if cards != [] or gone != [] or org.type == "team",
          do: [
            %{org: org, role: role, cards: cards, unlinked: gone, unlinked_total: gone_total}
          ],
          else: []
      end)

    # Invitations wait here until the person accepts or declines one: opening the console
    # joins nothing.
    # Open critical and warning notices across the sites shown, most serious first.
    by_site = Map.new(listed, &{&1.site.uuid, &1.site})

    attention =
      listed
      |> Enum.reject(&(&1.site.status == "unlinked"))
      |> Enum.map(& &1.site.uuid)
      |> Notices.open_attention()
      |> Enum.map(&%{notice: &1, site: by_site[&1.site_uuid]})

    assign(socket,
      groups: groups,
      orgs: orgs,
      invites: Orgs.pending_invites(user),
      open_notices: attention
    )
  end

  defp subscribe(socket, orgs) do
    known = socket.assigns[:subscribed] || MapSet.new()
    uuids = MapSet.new(orgs, fn {org, _} -> org.uuid end)

    if connected?(socket) do
      uuids |> MapSet.difference(known) |> Enum.each(&Events.subscribe_org/1)
      # Organisations left meanwhile: their events no longer concern this page.
      known |> MapSet.difference(uuids) |> Enum.each(&Events.unsubscribe_org/1)
    end

    assign(socket, :subscribed, uuids)
  end

  @impl true
  def handle_event("accept_invite", %{"invite" => uuid}, socket) when is_binary(uuid),
    do: {:noreply, invite_done(socket, :accept, Orgs.accept_invite(socket.assigns.user, uuid))}

  def handle_event("decline_invite", %{"invite" => uuid}, socket) when is_binary(uuid),
    do: {:noreply, invite_done(socket, :decline, Orgs.decline_invite(socket.assigns.user, uuid))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp invite_done(socket, action, result) do
    {kind, text} = invite_result(action, result)
    socket |> put_flash(kind, text) |> load()
  end

  @impl true
  def handle_info({:phoenix_kit_console, _event, _payload}, socket),
    do: {:noreply, schedule_reload(socket)}

  def handle_info(:reload, socket),
    do: {:noreply, socket |> assign(:reload_pending, false) |> load()}

  def handle_info(:clock, socket), do: {:noreply, tick_clock(socket)}

  def handle_info(:tick, socket) do
    Process.send_after(self(), :tick, @tick_ms)
    {:noreply, load(socket)}
  end

  def handle_info(_msg, socket), do: {:noreply, socket}

  # Live values reach every open page of the organisation; this one reloads at most twice
  # a second.
  defp schedule_reload(%{assigns: %{reload_pending: true}} = socket), do: socket

  defp schedule_reload(socket) do
    Process.send_after(self(), :reload, 500)
    assign(socket, :reload_pending, true)
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :headed, length(assigns.orgs) > 1)

    ~H"""
    <div class="container flex flex-col mx-auto px-4 py-6 gap-6" id="console-sites">
      <.pending_invites rows={@invites} />
      <.open_notices rows={@open_notices} now={@now} zone={@zone} />
      <%= if @groups == [] do %>
        <.empty_state
          variant="featured"
          icon="hero-signal"
          title={gettext("No sites yet")}
          description={
            gettext(
              "Link your PhoenixKit sites to see them in one place: whether they are up, their versions, and what each one chooses to share."
            )
          }
        >
          <:cta>
            <.link navigate={Context.add_path()} class="btn btn-primary" id="console-add-first">
              <.icon name="hero-plus" class="w-4 h-4" /> {gettext("Add your first site")}
            </.link>
            <.link navigate={Context.new_org_path()} class="btn btn-ghost" id="console-new-org-first">
              <.icon name="hero-building-office" class="w-4 h-4" /> {gettext("New organisation")}
            </.link>
          </:cta>
        </.empty_state>
      <% else %>
        <div class="space-y-6">
          <section
            :for={{group, i} <- Enum.with_index(@groups)}
            id={"org-#{group.org.uuid}"}
            class="space-y-3"
          >
            <div :if={@headed} class="flex items-center gap-3">
              <h2 class="text-sm font-semibold text-base-content/70 min-w-0 truncate">
                {group.org.name}
              </h2>
              <.link
                navigate={Context.org_team_path(group.org)}
                class="btn btn-ghost btn-xs"
                id={"org-team-#{group.org.uuid}"}
              >
                <.icon name="hero-user-group" class="w-4 h-4" /> {gettext("Team")}
              </.link>
            </div>
            <p :if={group.cards == [] and group.unlinked == []} class="text-sm text-base-content/60">
              {gettext("No sites in this organisation yet. Choose it when you approve a site.")}
            </p>
            <div :if={group.cards != [] or i == length(@groups) - 1} class="@container">
              <div class="grid gap-3 sm:gap-4 @4xl:grid-cols-2 @[84rem]:grid-cols-3 @4xl:auto-rows-fr">
                <.site_card :for={card <- group.cards} card={card} now={@now} zone={@zone} />
                <.add_card :if={i == length(@groups) - 1} />
              </div>
            </div>
            <.unlinked_list
              :if={group.unlinked != []}
              org={group.org}
              rows={group.unlinked}
              total={group.unlinked_total}
              zone={@zone}
            />
          </section>
          <div>
            <.link navigate={Context.new_org_path()} class="btn btn-ghost btn-sm" id="console-new-org">
              <.icon name="hero-building-office" class="w-4 h-4" /> {gettext("New organisation")}
            </.link>
          </div>
        </div>
      <% end %>
    </div>
    """
  end

  attr(:card, :map, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  defp site_card(assigns) do
    ~H"""
    <div
      id={"site-#{@card.site.uuid}"}
      class="card min-w-0 bg-base-100 shadow-sm border border-base-200 hover:border-primary/60 transition h-full"
    >
      <div class="card-body p-3 sm:p-6 space-y-1.5 sm:space-y-4 h-full flex flex-col">
        <div class="min-w-0 space-y-0.5 sm:space-y-1">
          <h3
            class="text-lg sm:text-xl font-semibold text-base-content wrap-anywhere line-clamp-3"
            title={Sites.display_name(@card.site)}
          >
            <.link navigate={Context.site_path(@card.site)} class="hover:text-primary transition-colors">
              {Sites.display_name(@card.site)}
            </.link>
          </h3>
          <p class="text-xs font-mono text-base-content/50 truncate" title={@card.site.url}>
            {@card.site.url}
          </p>
          <.link
            :if={@card.alerts > 0}
            navigate={Context.site_path(@card.site)}
            class="badge badge-error badge-sm gap-1"
            id={"site-alerts-#{@card.site.uuid}"}
          >
            <.icon name="hero-bell-alert" class="w-3 h-3" />
            {ngettext("%{count} alert", "%{count} alerts", @card.alerts)}
          </.link>
          <.link
            :if={@card.notices}
            navigate={Context.site_path(@card.site, :notices)}
            class={[
              "badge badge-sm gap-1",
              case elem(@card.notices, 1) do
                "critical" -> "badge-error"
                "warning" -> "badge-warning"
                _ -> "badge-info"
              end
            ]}
            id={"site-notices-#{@card.site.uuid}"}
          >
            <.icon name="hero-megaphone" class="w-3 h-3" />
            {ngettext("%{count} open notice", "%{count} open notices", elem(@card.notices, 0))}
          </.link>
          <p class="hidden sm:block text-xs text-base-content/60 truncate [&_time]:pointer-events-none">
            <%= if @card.site.last_seen_at do %>
              {gettext("Checked in")} <.ago datetime={@card.site.last_seen_at} now={@now} zone={@zone} />
            <% else %>
              {gettext("No check-in yet")}
            <% end %>
          </p>
        </div>

        <div class="grid grid-cols-2 gap-1.5 sm:gap-3">
          <div class="rounded-lg bg-base-200/60 px-1.5 py-1 sm:px-3 sm:py-2 text-center">
            <p class="text-[10px] sm:text-xs uppercase tracking-wide text-base-content/60">
              PhoenixKit
            </p>
            <p class="text-sm sm:text-base font-semibold text-base-content truncate">
              {@card.site.phoenix_kit_version || "—"}
            </p>
          </div>
          <div
            class={["rounded-lg px-1.5 py-1 sm:px-3 sm:py-2 text-center", tone_bg(@card)]}
            data-state={@card.state}
          >
            <p class={["text-[10px] sm:text-xs uppercase tracking-wide", tone_text(@card)]}>
              {gettext("Status")}
            </p>
            <p class={["text-sm sm:text-base font-semibold truncate", tone_text(@card)]}>
              {status_text(@card)}
            </p>
          </div>
        </div>

        <div class="@container flex flex-nowrap items-center gap-1.5 mt-auto min-w-0">
          <.button
            navigate={Context.site_path(@card.site)}
            aria-label={gettext("Open")}
            variant="primary"
            size="xs"
            class="shrink min-w-0"
          >
            <.icon name="hero-arrow-right" class="w-4 h-4 shrink-0" />
            <span class="hidden @[24rem]:inline truncate">{gettext("Open")}</span>
          </.button>
          <.button
            navigate={Context.site_path(@card.site, :settings)}
            aria-label={gettext("Settings")}
            variant="outline"
            size="xs"
            class="shrink min-w-0"
          >
            <.icon name="hero-cog-6-tooth" class="w-4 h-4 shrink-0" />
            <span class="hidden @[24rem]:inline truncate">{gettext("Settings")}</span>
          </.button>
          <.button
            href={@card.site.url}
            target="_blank"
            rel="noopener"
            aria-label={gettext("Visit site")}
            variant="outline"
            size="xs"
            class="shrink min-w-0"
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-4 h-4 shrink-0" />
            <span class="hidden @[24rem]:inline truncate">{gettext("Visit")}</span>
          </.button>
        </div>
      </div>
    </div>
    """
  end

  attr(:org, :map, required: true)
  attr(:rows, :list, required: true)
  attr(:total, :integer, required: true)
  attr(:zone, :string, default: nil)

  # Sites that were unlinked (revoked here, or forgotten by the site): read-only, collapsed,
  # each opening its page, which says when and why it stopped. Whether it is open is the
  # browser's: without `ignore_attributes` the page's next update (its clock ticks every
  # second) would close it again.
  defp unlinked_list(assigns) do
    ~H"""
    <details
      class="rounded-lg border border-base-200 bg-base-100"
      id={"unlinked-#{@org.uuid}"}
      phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
    >
      <summary class="cursor-pointer px-4 py-2 text-sm text-base-content/70">
        {gettext("Unlinked sites (%{count})", count: @total)}
      </summary>
      <ul class="divide-y divide-base-200 border-t border-base-200">
        <li
          :for={site <- @rows}
          class="flex flex-wrap items-center gap-x-3 gap-y-0.5 px-4 py-2 text-sm"
          id={"unlinked-site-#{site.uuid}"}
        >
          <.link navigate={Context.site_path(site)} class="font-medium hover:text-primary wrap-anywhere">
            {Sites.display_name(site)}
          </.link>
          <span class="text-xs font-mono text-base-content/50 truncate">{site.url}</span>
          <span class="ml-auto text-xs text-base-content/60">
            {gettext("Unlinked %{date}", date: exact_time(site.unlinked_at, @zone, seconds: false))}
          </span>
        </li>
      </ul>
      <p :if={@total > length(@rows)} class="border-t border-base-200 px-4 py-2 text-xs text-base-content/60">
        {gettext("The %{shown} most recent are shown.", shown: length(@rows))}
      </p>
    </details>
    """
  end

  defp add_card(assigns) do
    ~H"""
    <.link
      navigate={Context.add_path()}
      id="console-add-site"
      aria-label={gettext("Add site")}
      class="card h-full min-h-40 border-2 border-dashed border-base-content/25 bg-base-200/40 shadow-none transition hover:border-primary/70 hover:bg-base-100 group"
    >
      <div class="card-body h-full items-center justify-center gap-2 text-base-content/70 transition-colors group-hover:text-primary">
        <.icon name="hero-plus" class="w-10 h-10" />
        <span class="text-sm font-medium">{gettext("Add site")}</span>
      </div>
    </.link>
    """
  end

  # The Status figure: what the badge says, or "Needs attention" when the site is online
  # but one of its items warns.
  defp status_text(%{state: :online, attention: [_ | _]}), do: gettext("Needs attention")
  defp status_text(%{state: state}), do: state_label(state)

  defp tone(%{state: :online, attention: [_ | _]}), do: :warning
  defp tone(%{state: :online}), do: :success
  defp tone(%{state: :forked}), do: :error
  defp tone(%{state: state}) when state in [:stale, :quarantined], do: :warning
  defp tone(_), do: :neutral

  defp tone_bg(card) do
    case tone(card) do
      :success -> "bg-success/10"
      :warning -> "bg-warning/10"
      :error -> "bg-error/10"
      :neutral -> "bg-base-200/60"
    end
  end

  defp tone_text(card) do
    case tone(card) do
      :success -> "text-success"
      :warning -> "text-warning"
      :error -> "text-error"
      :neutral -> "text-base-content/70"
    end
  end

  attr(:rows, :list, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)

  # Open critical and warning notices of every site shown, most serious first: the site's
  # own words, under its name.
  defp open_notices(%{rows: []} = assigns), do: ~H""

  defp open_notices(assigns) do
    ~H"""
    <section class="flex flex-col gap-2" id="open-notices" role="status">
      <h2 class="text-sm font-semibold text-base-content/70">{gettext("Open notices")}</h2>
      <.link
        :for={%{notice: n, site: site} <- @rows}
        navigate={Context.site_path(site, :notices) <> "#notice-" <> n.uuid}
        class={[
          "flex flex-wrap items-center gap-x-3 gap-y-1 rounded-lg border px-4 py-2 text-sm hover:bg-base-200",
          if(n.level == "critical", do: "border-error/40 bg-error/5", else: "border-warning/40 bg-warning/5")
        ]}
        id={"open-notice-" <> n.uuid}
      >
        <.level_badge level={n.level} />
        <span class="font-semibold">{AlertNotifyWorker.site_name(site)}</span>
        <span class="break-words min-w-0">{n.title}</span>
        <span class="text-xs text-base-content/60 ml-auto [&_time]:pointer-events-none">
          <.ago datetime={n.first_at} now={@now} zone={@zone} />
        </span>
      </.link>
    </section>
    """
  end
end
