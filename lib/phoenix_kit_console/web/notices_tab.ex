defmodule PhoenixKitConsole.Web.NoticesTab do
  @moduledoc """
  A site's Notices tab (`PhoenixKitConsole.Web.SiteLive`, `:notices`): what the site
  reported (`PhoenixKitConsole.Notices`), the person's own controls (mute, channels) and
  the owners' (allow or block, the minimum level that notifies, ending a hold).

  Everything a notice says is the site's text: shown escaped, line breaks kept, links as
  plain text (never an `<a>`), under "From <host>", the host of the address the site was
  linked from.
  """
  use Phoenix.Component
  use Gettext, backend: PhoenixKitConsole.Gettext

  import PhoenixKitConsole.Web.Components, only: [ago: 1]
  import PhoenixKitWeb.Components.Core.Icon, only: [icon: 1]

  alias PhoenixKitConsole.{AlertNotifyWorker, Notices}

  attr(:level, :string, required: true)

  @doc "A notice's level as a badge."
  def level_badge(assigns) do
    ~H"""
    <span class={[
      "badge badge-sm",
      case @level do
        "critical" -> "badge-error"
        "warning" -> "badge-warning"
        _ -> "badge-info"
      end
    ]}>
      {level_label(@level)}
    </span>
    """
  end

  @doc false
  def level_label("critical"), do: gettext("Critical")
  def level_label("warning"), do: gettext("Warning")
  def level_label(_), do: gettext("Info")

  attr(:site, :map, required: true)
  attr(:notices, :list, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)
  attr(:full, :boolean, default: false)
  attr(:prefs, :list, default: nil)
  attr(:muted, :boolean, default: false)
  attr(:can_receive, :boolean, default: false)
  attr(:can_manage, :boolean, default: false)

  @doc "The whole tab."
  def notices_tab(assigns) do
    assigns =
      assigns
      |> assign(:host, AlertNotifyWorker.site_name(assigns.site))
      |> assign(:held, Notices.held?(assigns.site, assigns.now))
      # Storage full also offers it: resolves of nothing open fill it without a card.
      |> assign(:closed?, assigns.full or Enum.any?(assigns.notices, &(&1.state != "open")))

    ~H"""
    <div class="flex flex-col gap-4" id="notices-tab">
      <p class="text-sm text-base-content/70" id="notices-intro">
        {gettext(
          "What the site reports itself: a problem it found, and when it is over. The words are the site's own, from %{host}; links in them are not followed.",
          host: @host
        )}
      </p>

      <div :if={@site.notices_mode == "block"} class="alert alert-warning text-sm" id="notices-blocked">
        <.icon name="hero-no-symbol" class="w-5 h-5" />
        <span>{gettext("An owner blocked this site's notices: new ones are refused, and nobody is told.")}</span>
      </div>

      <div :if={@held} class="alert alert-warning text-sm [&_time]:pointer-events-none" id="notices-held">
        <.icon name="hero-pause-circle" class="w-5 h-5" />
        <span>
          {gettext(
            "This site sent more notices than its limit. They are kept here, and nobody is told about new ones until"
          )}
          <.ago datetime={@site.notices_held_until} now={@now} zone={@zone} />.
        </span>
        <button
          :if={@can_manage}
          type="button"
          phx-click="release_notices"
          class="btn btn-sm"
          id="notices-release"
        >
          {gettext("Release now")}
        </button>
      </div>

      <div :if={@full} class="alert alert-warning text-sm" id="notices-full">
        <.icon name="hero-archive-box-x-mark" class="w-5 h-5" />
        <span>
          {gettext(
            "This site holds as many notices as the console keeps for one site. New ones wait on the site until an owner deletes closed ones here."
          )}
        </span>
      </div>

      <div
        :if={@notices == []}
        class="rounded-xl border border-dashed border-base-300 p-8 text-sm text-base-content/70 flex flex-col gap-3"
        id="notices-empty"
      >
        <p class="font-semibold text-base-content">{gettext("No notices yet")}</p>
        <p>
          {gettext(
            "A site sends a notice from its own code, once its admin switched notices on in the site's Settings → Console:"
          )}
        </p>
        <pre class="text-xs bg-base-200 rounded-lg p-3 overflow-x-auto"><code>{example()}</code></pre>
      </div>

      <div :if={@notices != []} class="flex flex-col gap-3" id="notices-list">
        <.notice_card
          :for={notice <- @notices}
          notice={notice}
          host={@host}
          now={@now}
          zone={@zone}
          can_receive={@can_receive}
          can_manage={@can_manage}
        />
      </div>

      <div :if={@can_manage and @closed?} class="flex justify-end">
        <button
          type="button"
          phx-click="delete_closed_notices"
          data-confirm={gettext("Delete every resolved and dismissed notice of this site, with its history? This can't be undone.")}
          class="btn btn-sm btn-ghost text-error"
          id="notices-delete-closed"
        >
          {gettext("Delete closed notices")}
        </button>
      </div>

      <.your_notices prefs={@prefs} muted={@muted} can_receive={@can_receive} />
      <.owner_notices :if={@can_manage} site={@site} />
    </div>
    """
  end

  defp example do
    ~s|PhoenixKit.ConsoleAgent.notify("shelly.signed_out",
  level: :critical,
  title: "Shelly signed out all accounts",
  message: "Boilers can't be controlled until someone signs in again."
)

PhoenixKit.ConsoleAgent.resolve("shelly.signed_out")|
  end

  attr(:notice, :map, required: true)
  attr(:host, :string, required: true)
  attr(:now, :any, required: true)
  attr(:zone, :string, default: nil)
  attr(:can_receive, :boolean, default: false)
  attr(:can_manage, :boolean, default: false)

  defp notice_card(assigns) do
    ~H"""
    <div
      class={[
        "rounded-xl border p-4 flex flex-col gap-2 text-sm",
        if(@notice.state == "open",
          do:
            case @notice.level do
              "critical" -> "border-error/40 bg-error/5"
              "warning" -> "border-warning/40 bg-warning/5"
              _ -> "border-info/30 bg-base-100"
            end,
          else: "border-base-300 bg-base-100 opacity-80"
        )
      ]}
      id={"notice-" <> @notice.uuid}
    >
      <div class="flex flex-wrap items-center gap-2">
        <.level_badge level={@notice.level} />
        <span class={["badge badge-sm badge-outline", @notice.state == "open" && "badge-neutral"]}>
          {state_label(@notice.state)}
        </span>
        <span class="text-xs text-base-content/60">
          {gettext("From %{host}", host: @host)}
        </span>
        <span class="text-xs text-base-content/60 ml-auto [&_time]:pointer-events-none">
          <.ago datetime={@notice.last_at} now={@now} zone={@zone} />
        </span>
      </div>

      <p class="font-semibold break-words" id={"notice-title-" <> @notice.uuid}>{@notice.title}</p>
      <p :if={@notice.message} class="whitespace-pre-line break-words text-base-content/80">
        {@notice.message}
      </p>
      <p
        :if={@notice.state == "resolved" and @notice.resolution_message}
        class="whitespace-pre-line break-words text-success"
      >
        {@notice.resolution_message}
      </p>
      <details :if={@notice.first_title != @notice.title or @notice.first_message != @notice.message} class="text-xs">
        <summary class="cursor-pointer text-base-content/60">{gettext("First report")}</summary>
        <p class="font-semibold mt-1 break-words">{@notice.first_title}</p>
        <p :if={@notice.first_message} class="whitespace-pre-line break-words">{@notice.first_message}</p>
      </details>

      <div class="flex flex-wrap items-center gap-x-3 gap-y-1 text-xs text-base-content/60 [&_time]:pointer-events-none">
        <span>{gettext("first")} <.ago datetime={@notice.first_at} now={@now} zone={@zone} /></span>
        <span :if={@notice.occurrences > 1}>
          {ngettext("reported %{count} time", "reported %{count} times", @notice.occurrences)}
        </span>
        <span :if={@notice.resolved_at}>
          {gettext("resolved")} <.ago datetime={@notice.resolved_at} now={@now} zone={@zone} />
        </span>
        <span :if={@notice.dismissed_at}>
          {gettext("dismissed")} <.ago datetime={@notice.dismissed_at} now={@now} zone={@zone} />
        </span>
        <span id={"notice-delivery-" <> @notice.uuid}>{delivery_label(@notice.delivery)}</span>
      </div>

      <div :if={(@can_receive and @notice.state == "open") or @can_manage} class="flex gap-2 justify-end">
        <button
          :if={@can_receive and @notice.state == "open"}
          type="button"
          phx-click="dismiss_notice"
          phx-value-id={@notice.uuid}
          class="btn btn-xs btn-outline"
          id={"notice-dismiss-" <> @notice.uuid}
        >
          {gettext("Dismiss")}
        </button>
        <button
          :if={@can_manage}
          type="button"
          phx-click="delete_notice"
          phx-value-id={@notice.uuid}
          data-confirm={gettext("Delete this notice and its history? This can't be undone.")}
          class="btn btn-xs btn-ghost text-error"
          id={"notice-delete-" <> @notice.uuid}
        >
          {gettext("Delete")}
        </button>
      </div>
    </div>
    """
  end

  defp state_label("open"), do: gettext("Open")
  defp state_label("resolved"), do: gettext("Resolved")
  defp state_label(_), do: gettext("Dismissed")

  defp delivery_label("sent"), do: gettext("owners and operators were told")
  defp delivery_label("below_level"), do: gettext("nobody told: below the minimum level")
  defp delivery_label("held"), do: gettext("nobody told: the site was over its limit")
  defp delivery_label("cooldown"), do: gettext("told later: it came back soon after the last one")
  defp delivery_label(_), do: gettext("not told yet")

  attr(:prefs, :list, default: nil)
  attr(:muted, :boolean, default: false)
  attr(:can_receive, :boolean, default: false)

  defp your_notices(assigns) do
    ~H"""
    <div class="rounded-xl border border-base-300 bg-base-100 p-4 flex flex-col gap-3 text-sm" id="notices-yours">
      <p class="font-semibold flex items-center gap-2">
        <.icon name="hero-bell" class="w-5 h-5" /> {gettext("Your notifications")}
        <span :if={@muted} class="badge badge-ghost badge-sm">{gettext("muted")}</span>
      </p>
      <p :if={not @can_receive} class="text-base-content/60">
        {gettext("As a viewer you aren't told about this site's notices.")}
      </p>
      <div :if={@can_receive and @prefs} class="flex flex-col gap-1" id="notice-channels">
        <div :for={{level, pref} <- @prefs} :if={pref} class="flex flex-wrap items-center gap-2">
          <span class="w-20"><.level_badge level={level} /></span>
          <span class={["badge badge-sm", if(pref.in_app, do: "badge-success", else: "badge-ghost")]}>
            {gettext("in the console")} {if(pref.in_app, do: "✓", else: "✗")}
          </span>
          <span
            :for={{label, on} <- pref.channels}
            class={["badge badge-sm", if(on, do: "badge-success", else: "badge-ghost")]}
          >
            {label} {if(on, do: "✓", else: "✗")}
          </span>
        </div>
        <p class="text-xs text-base-content/60 mt-1">
          {gettext(
            "Each level is its own type under Console in your notification settings: turn email or Telegram on for critical notices only, for example."
          )}
          <a href={PhoenixKit.Utils.Routes.path("/admin/notifications/settings")} class="link">
            {gettext("Notification settings")}
          </a>
        </p>
      </div>
      <div :if={@can_receive}>
        <button type="button" phx-click="toggle_notices_mute" class="btn btn-sm btn-outline" id="notices-mute">
          {if(@muted,
            do: gettext("Unmute this site's notices"),
            else: gettext("Mute this site's notices")
          )}
        </button>
      </div>
    </div>
    """
  end

  attr(:site, :map, required: true)

  defp owner_notices(assigns) do
    ~H"""
    <div class="rounded-xl border border-base-300 bg-base-100 p-4 flex flex-col gap-3 text-sm" id="notices-owner">
      <p class="font-semibold">{gettext("For everyone (owners)")}</p>
      <form id="notices-settings-form" phx-change="notices_settings" class="flex flex-wrap gap-4">
        <div class="flex flex-col gap-1">
          <span id="notices-mode-label" class="text-xs text-base-content/70">{gettext("Notices from this site")}</span>
          <label class="select select-sm">
            <select name="mode" id="notices-mode" aria-labelledby="notices-mode-label">
              <option value="allow" selected={@site.notices_mode == "allow"}>{gettext("Allowed")}</option>
              <option value="block" selected={@site.notices_mode == "block"}>{gettext("Blocked")}</option>
            </select>
          </label>
        </div>
        <div class="flex flex-col gap-1">
          <span id="notices-min-level-label" class="text-xs text-base-content/70">{gettext("Tell people from")}</span>
          <label class="select select-sm">
            <select name="min_level" id="notices-min-level" aria-labelledby="notices-min-level-label">
              <option
                :for={level <- Enum.reverse(Notices.levels())}
                value={level}
                selected={@site.notices_min_level == level}
              >
                {level_label(level)}
              </option>
            </select>
          </label>
        </div>
      </form>
      <p class="text-xs text-base-content/60">
        {gettext(
          "Notices below that level are kept and shown here, but nobody is told. Blocked notices are refused and the site is told so."
        )}
      </p>
    </div>
    """
  end
end
