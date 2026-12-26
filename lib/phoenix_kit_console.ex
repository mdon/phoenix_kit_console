defmodule PhoenixKitConsole do
  @moduledoc """
  PhoenixKit Console: people link their PhoenixKit sites to one place and see them together.

  This module is the **console** (installed on phoenixkit.eu, or on any site that wants to
  be a console). The **site** side lives in core (`PhoenixKit.ConsoleAgent`): a site links
  itself from Settings → Console and checks in on its own clock.

  * Pages in the admin area, behind the `console` permission, as subtabs of Console:
    Sites (`/admin/console`), Add a site (`/admin/console/add`), approving a link
    (`/admin/console/link`), New organisation (`/admin/console/orgs/new`), an
    organisation's Team (`/admin/console/orgs/:id/team`), and each site's Overview (`/admin/console/sites/:id`),
    Team (`…/team`), Settings (`…/settings`) and module reports (`…/m/:source`). On a
    public console (phoenixkit.eu) the role new accounts get holds `console`, so a customer
    sees this and nothing else of the admin area.
  * The protocol at the root of the site (`PhoenixKitConsole.Routes`):
    `GET /console/link`, `POST /console/api/v1/link/exchange`,
    `POST /console/api/v1/check-in`, `POST /console/api/v1/unlink`, `GET /console/api/v1/live`.
  * Tables: `PhoenixKitConsole.Migrations`.
  * One permission function: `PhoenixKitConsole.Authz.can?/4`.
  * Services plug in through `PhoenixKitConsole.Service` (none yet).

  How it works and the protocol: the package README.
  """
  use PhoenixKit.Module
  use Gettext, backend: PhoenixKitConsole.Gettext

  require Logger

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Settings
  alias PhoenixKitConsole.{Items, Sites}
  alias PhoenixKitConsole.Web.{Context, SettingsLive}

  @version Mix.Project.config()[:version]

  @impl PhoenixKit.Module
  def module_key, do: "console"

  @impl PhoenixKit.Module
  def module_name, do: "Console"

  @impl PhoenixKit.Module
  def enabled? do
    Settings.get_boolean_setting("console_enabled", false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @impl PhoenixKit.Module
  def enable_system,
    do: Settings.update_boolean_setting_with_module("console_enabled", true, module_key())

  @impl PhoenixKit.Module
  def disable_system,
    do: Settings.update_boolean_setting_with_module("console_enabled", false, module_key())

  @impl PhoenixKit.Module
  def version, do: @version

  @impl PhoenixKit.Module
  def get_config, do: %{enabled: enabled?()}

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: module_key(),
      label: "Console",
      icon: "hero-signal",
      description:
        "Link PhoenixKit sites and see them together: their organisations, sites and members",
      gettext_backend: PhoenixKitConsole.Gettext,
      gettext_domain: "default"
    }
  end

  @doc "The coordinator for the console database migrations."
  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitConsole.Migrations

  @doc "The public protocol routes mounted at the console origin."
  @impl PhoenixKit.Module
  def route_module, do: PhoenixKitConsole.Routes

  @impl PhoenixKit.Module
  def reserved_route_prefixes, do: ["console"]

  @doc """
  The columns that hold values encrypted with PhoenixKit's integration key, as
  `{table, primary key column, column}`, so core re-encrypts them when that key is rotated
  (only values starting with `enc:v1:` are touched): the console's own signing key, and
  snapshot bodies (personal data always, everything with `encrypt_snapshots: true`).

  Core calls this when it knows the callback (the release after 3.13.0); until then it is
  a plain function nothing calls, so it is no `@impl`.
  """
  @spec encrypted_columns() :: [{String.t(), String.t(), String.t()}]
  def encrypted_columns do
    [
      {"phoenix_kit_console_keys", "uuid", "private_key"},
      {"phoenix_kit_console_snapshots", "uuid", "body"}
    ]
  end

  @doc """
  The notification types people set their channels for, under **Console**: Site alerts
  (`console.alerts`: a site stopped checking in, `PhoenixKitConsole.Alerts`), and one per
  level of the notices sites send (`console.notices_critical`, `console.notices_warning`,
  `console.notices_info`, `PhoenixKitConsole.NoticeNotifyWorker`), so a person can have
  critical notices by email or Telegram and the rest in the bell. In-app by default;
  email, Telegram or push once a person turns the channel on for it (core's routing is
  fail-closed). Shown to people holding `console`; a notice delivered after its reader
  stopped receiving the organisation's alerts goes out with its line only (`visible`).
  """
  @impl PhoenixKit.Module
  def notification_types do
    [
      %{
        key: "console",
        label: "Console",
        description: "The sites you follow in PhoenixKit Console",
        actions: [],
        default: true,
        preference_permission: module_key(),
        gettext_backend: PhoenixKitConsole.Gettext,
        visible: {PhoenixKitConsole.AlertNotifyWorker, :visible?},
        sub_types: [
          %{
            key: "alerts",
            label: "Site alerts",
            description: "A site stopped checking in, or is back",
            example: "nordswitch.eu stopped checking in (last seen 26 Dec 14:25 UTC).",
            actions: PhoenixKitConsole.AlertNotifyWorker.actions(),
            default: true
          },
          %{
            key: "notices_critical",
            label: "Critical site notices",
            description: "A site reports something critical, and when it is over",
            example: "nordswitch.eu reports: Shelly signed out all accounts",
            actions: PhoenixKitConsole.NoticeNotifyWorker.actions("critical"),
            default: true
          },
          %{
            key: "notices_warning",
            label: "Site warnings",
            description: "A site reports a warning, and when it is over",
            example: "nordswitch.eu reports: 2 boilers offline",
            actions: PhoenixKitConsole.NoticeNotifyWorker.actions("warning"),
            default: true
          },
          %{
            key: "notices_info",
            label: "Site info notices",
            description: "A site reports something for information",
            example: "nordswitch.eu reports: Maintenance window started",
            actions: PhoenixKitConsole.NoticeNotifyWorker.actions("info"),
            default: true
          }
        ]
      }
    ]
  end

  @impl PhoenixKit.Module
  def oban_crons, do: [{"*/5 * * * *", PhoenixKitConsole.PruneWorker}]

  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_console]

  @doc """
  Admin → Settings → Console: the opt-in switches for grouping and compacting history and
  for deleting old daily points and old snapshots (`PhoenixKitConsole.Retention`), for the site's own admins only.
  """
  @impl PhoenixKit.Module
  def settings_tabs do
    [
      %Tab{
        id: :admin_settings_console,
        label: "Console",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        icon: "hero-signal",
        path: "console",
        priority: 660,
        level: :admin,
        permission: module_key(),
        parent: :admin_settings,
        # Every customer of a public console holds `console`; the page is for the site's
        # admins (SettingsLive sends everyone else back).
        visible: &SettingsLive.allowed?/1,
        live_view: {SettingsLive, :index}
      }
    ]
  end

  @impl PhoenixKit.Module
  def admin_tabs do
    [
      %Tab{
        id: :admin_console,
        label: "Console",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console",
        priority: 660,
        level: :admin,
        permission: module_key(),
        icon: "hero-signal",
        match: :prefix,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        dynamic_children: &__MODULE__.console_children/1,
        live_view: {PhoenixKitConsole.Web.SitesLive, :index}
      },
      %Tab{
        id: :admin_console_add,
        label: "Add a site",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/add",
        priority: 661,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.AddSiteLive, :index}
      },
      %Tab{
        id: :admin_console_link,
        label: "Link a site",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/link",
        priority: 662,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.LinkLive, :index}
      },
      %Tab{
        id: :admin_console_org_new,
        label: "New organisation",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/orgs/new",
        priority: 667,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.NewOrgLive, :index}
      },
      %Tab{
        id: :admin_console_org_team,
        label: "Team",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/orgs/:id/team",
        priority: 668,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.TeamLive, :org}
      },
      %Tab{
        id: :admin_console_site,
        label: "Overview",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id",
        priority: 663,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.SiteLive, :show}
      },
      %Tab{
        id: :admin_console_site_team,
        label: "Team",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id/team",
        priority: 664,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.TeamLive, :index}
      },
      %Tab{
        id: :admin_console_site_settings,
        label: "Settings",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id/settings",
        priority: 665,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.SiteLive, :settings}
      },
      %Tab{
        id: :admin_console_site_source,
        label: "Shared",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id/m/:source",
        priority: 666,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.SiteLive, :source}
      },
      %Tab{
        id: :admin_console_site_notices,
        label: "Notices",
        gettext_backend: PhoenixKitConsole.Gettext,
        gettext_domain: "default",
        path: "console/sites/:id/notices",
        priority: 667,
        level: :admin,
        permission: module_key(),
        parent: :admin_console,
        visible: false,
        live_view: {PhoenixKitConsole.Web.SiteLive, :notices}
      }
    ]
  end

  @doc """
  Pins every label this module declares as plain data as a gettext msgid.

  `permission_metadata/0`, `admin_tabs/0` and `console_children/1` declare their labels as
  string literals in maps and structs, which `mix gettext.extract` cannot see; core
  translates them at render time through each declaration's `gettext_backend` /
  `gettext_domain`, and that lookup only resolves when the msgid is in this module's
  catalogue. `dgettext_noop/2` registers the msgid and returns it unchanged; nothing here
  runs at request time. Add a tab or rename a label and this list changes with it, or the
  sidebar shows the English label in every locale (a test compares the two).
  """
  @spec translatable_labels() :: [String.t()]
  def translatable_labels do
    [
      dgettext_noop("default", "Console"),
      dgettext_noop("default", "Add a site"),
      dgettext_noop("default", "Link a site"),
      dgettext_noop("default", "Overview"),
      dgettext_noop("default", "Team"),
      dgettext_noop("default", "Settings"),
      dgettext_noop("default", "Shared"),
      dgettext_noop("default", "New organisation"),
      dgettext_noop("default", "Notices"),
      # notification_types/0
      dgettext_noop("default", "The sites you follow in PhoenixKit Console"),
      dgettext_noop("default", "Site alerts"),
      dgettext_noop("default", "A site stopped checking in, or is back"),
      dgettext_noop("default", "nordswitch.eu stopped checking in (last seen 26 Dec 14:25 UTC)."),
      dgettext_noop("default", "Critical site notices"),
      dgettext_noop("default", "A site reports something critical, and when it is over"),
      dgettext_noop("default", "nordswitch.eu reports: Shelly signed out all accounts"),
      dgettext_noop("default", "Site warnings"),
      dgettext_noop("default", "A site reports a warning, and when it is over"),
      dgettext_noop("default", "nordswitch.eu reports: 2 boilers offline"),
      dgettext_noop("default", "Site info notices"),
      dgettext_noop("default", "A site reports something for information"),
      dgettext_noop("default", "nordswitch.eu reports: Maintenance window started")
    ]
  end

  @doc """
  The sidebar under Console: one entry per site the signed-in person sees, each opening to
  its Overview, Team and Settings. Read on every admin page, so a database blip gives an
  empty list rather than a broken sidebar.
  """
  @spec console_children(term()) :: [Tab.t()]
  def console_children(scope) do
    case scope do
      %{user: %{uuid: _} = user} ->
        listed = Sites.list_for_user(user)
        # One query for all of them, not one per site.
        with_notices =
          PhoenixKitConsole.Notices.sites_with_notices(Enum.map(listed, & &1.site.uuid))

        listed
        |> Enum.with_index()
        |> Enum.flat_map(fn {%{site: site, role: role}, idx} ->
          business = Context.can?(%{role: role}, :view_business)
          link = Sites.current_link(site)
          sources = Items.sources(link, business: business)

          notices? =
            PhoenixKitConsole.Notices.capable?(link) or MapSet.member?(with_notices, site.uuid)

          site_tabs(site, sources, notices?, idx, 670 + idx * 20)
        end)

      _ ->
        []
    end
  rescue
    e in [Ecto.QueryError, DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("[Console] sidebar sites failed: #{inspect(e)}")
      []
  end

  # Tab ids are atoms, so they come from positions, never from a site's id or the source
  # names a site sends: those would make a new atom for every site ever listed.
  defp site_tabs(site, sources, notices?, idx, priority) do
    base = "console/sites/#{site.uuid}"
    id = :"admin_console_s#{idx}"

    site_tab = %Tab{
      id: id,
      label: Sites.display_name(site),
      icon: "hero-globe-alt",
      path: base,
      priority: priority,
      level: :admin,
      permission: module_key(),
      match: :prefix,
      parent: :admin_console,
      subtab_display: :when_active,
      highlight_with_subtabs: false
    }

    # One tab per module sharing something (Web Analytics…), between Overview and Team.
    source_tabs =
      for source <- Enum.take(sources, 12),
          do:
            {"m_" <> slug(source), Items.source_label(source), source_icon(source),
             base <> "/m/" <> source, :prefix, false}

    notices_tab =
      if notices?,
        do: [{"notices", "Notices", "hero-bell-alert", base <> "/notices", :prefix, true}],
        else: []

    children =
      ([{"overview", "Overview", "hero-squares-2x2", base, :exact, true}] ++
         notices_tab ++
         source_tabs ++
         [
           {"team", "Team", "hero-user-group", base <> "/team", :prefix, true},
           {"settings", "Settings", "hero-cog-6-tooth", base <> "/settings", :prefix, true}
         ])
      |> Enum.with_index(1)
      |> Enum.map(fn {{_key, label, icon, path, match, translate?}, n} ->
        %Tab{
          id: :"#{id}_#{n}",
          label: label,
          gettext_backend: if(translate?, do: PhoenixKitConsole.Gettext),
          gettext_domain: if(translate?, do: "default"),
          icon: icon,
          path: path,
          priority: priority + n,
          level: :admin,
          permission: module_key(),
          match: match,
          parent: id
        }
      end)

    [site_tab | children]
  end

  defp slug(source), do: String.replace(source, ~r/[^a-z0-9_]/, "")

  defp source_icon("web_analytics"), do: "hero-chart-bar"
  defp source_icon("app"), do: "hero-squares-plus"
  defp source_icon(_source), do: "hero-puzzle-piece"
end
