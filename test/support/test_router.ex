defmodule PhoenixKitConsole.Test.RouteMacros do
  @moduledoc false
  # Splices the module's real route table into the test router.
  defmacro console_routes, do: PhoenixKitConsole.Routes.generate("/")
end

defmodule PhoenixKitConsole.Test.Router do
  @moduledoc """
  Minimal router for the test suite: the protocol routes exactly as the host gets them
  (`PhoenixKitConsole.Routes.generate/1`), and the admin pages at the paths
  `PhoenixKit.Utils.Routes.path/1` produces on a single-language test site.
  """

  use Phoenix.Router

  import Phoenix.LiveView.Router

  alias PhoenixKitConsole.Test.RouteMacros

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, {PhoenixKitConsole.Test.Layouts, :root})
    plug(:protect_from_forgery)
  end

  require RouteMacros
  RouteMacros.console_routes()

  scope "/admin", PhoenixKitConsole.Web do
    pipe_through(:browser)

    live_session :console_test,
      layout: {PhoenixKitConsole.Test.Layouts, :app},
      on_mount: {PhoenixKitConsole.Test.Hooks, :assign_scope} do
      live("/console", SitesLive, :index)
      live("/console/add", AddSiteLive, :index)
      live("/console/link", LinkLive, :index)
      live("/console/orgs/new", NewOrgLive, :index)
      live("/console/orgs/:id/team", TeamLive, :org)
      live("/console/sites/:id", SiteLive, :show)
      live("/console/sites/:id/team", TeamLive, :index)
      live("/console/sites/:id/settings", SiteLive, :settings)
      live("/console/sites/:id/m/:source", SiteLive, :source)
      live("/console/sites/:id/notices", SiteLive, :notices)
      live("/settings/console", SettingsLive, :index)
    end
  end
end
