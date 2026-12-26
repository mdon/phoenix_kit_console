defmodule PhoenixKitConsole.Web.Context do
  @moduledoc """
  What every console page needs: the signed-in person, their organisations and the one in
  view, what their role there allows, the header trail and the paths.

  The organisation in view is `?org=<uuid>` when the person belongs to more than one, else
  their only one (everyone has a personal organisation, made on the first visit). Lists
  are read from the person's own memberships, so a foreign organisation or site simply
  doesn't open; every action is checked again by the context function it calls
  (`PhoenixKitConsole.Authz`).
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  import Phoenix.Component, only: [assign: 2, assign: 3]

  alias PhoenixKit.Utils.{Routes, TimeZone}
  alias PhoenixKitConsole.{Authz, Events, Orgs, Sites}

  @doc "The signed-in person, or nil."
  def current_user(socket) do
    case socket.assigns[:phoenix_kit_current_scope] do
      %{user: %{uuid: _} = user} -> user
      _ -> socket.assigns[:phoenix_kit_current_user]
    end
  end

  @doc """
  Finds `site_uuid` among the person's organisations: assigns `site`, `org` and `role`,
  or redirects to the console when access is missing, including on a later refresh.
  """
  def assign_site(socket, site_uuid) do
    user = socket.assigns[:user] || current_user(socket)
    # Opening a site's address never takes up an invitation: the person accepts it on the
    # console's page first (`Orgs.accept_invite/2`).
    case Sites.get_for_user(user, site_uuid) do
      %{site: site, org: org, role: role} ->
        socket
        |> assign(user: user, site: site, org: org, role: role)
        |> subscribe(org)

      nil ->
        socket
        |> assign(user: user, site: nil, org: nil, role: nil)
        |> subscribe(nil)
        |> Phoenix.LiveView.put_flash(:error, gettext("That site isn't in your console."))
        |> Phoenix.LiveView.push_navigate(to: sites_path())
    end
  end

  @doc """
  Finds `org_uuid` among the person's own organisations: assigns `org` and `role` (and no
  `site`), or redirects to the console when they aren't in it, including on a later refresh.
  """
  def assign_org(socket, org_uuid) do
    user = socket.assigns[:user] || current_user(socket)

    found =
      user && Enum.find(Orgs.list_for_user(user), fn {org, _role} -> org.uuid == org_uuid end)

    case found do
      {org, role} ->
        socket
        |> assign(user: user, site: nil, org: org, role: role)
        |> subscribe(org)

      nil ->
        socket
        |> assign(user: user, site: nil, org: nil, role: nil)
        |> subscribe(nil)
        |> Phoenix.LiveView.put_flash(:error, gettext("That organisation isn't in your console."))
        |> Phoenix.LiveView.push_navigate(to: sites_path())
    end
  end

  defp subscribe(socket, org) do
    previous = socket.assigns[:subscribed]
    uuid = org && org.uuid

    if Phoenix.LiveView.connected?(socket) and previous != uuid do
      if previous, do: Events.unsubscribe_org(previous)
      if uuid, do: Events.subscribe_org(uuid)
    end

    assign(socket, :subscribed, uuid)
  end

  @doc "Whether the person's role in the organisation in view allows `action`."
  def can?(assigns, action), do: Authz.grants(assigns[:role] || "") |> Enum.member?(action)

  @doc "The header trail: `title`, under Console unless it is the landing page."
  def trail(socket, title, crumbs \\ [])

  def trail(socket, :landing, _crumbs),
    do: assign(socket, page_title: gettext("Console"), page_section: nil, page_crumbs: [])

  def trail(socket, title, crumbs) do
    assign(socket,
      page_title: title,
      page_section: gettext("Console"),
      page_section_path: sites_path(),
      page_crumbs: crumbs
    )
  end

  @doc "The header trail of a site's page: Console / site / `title` (the site alone on its overview)."
  def site_trail(socket, site, nil), do: trail(socket, Sites.display_name(site))

  def site_trail(socket, site, title),
    do: trail(socket, title, [%{label: Sites.display_name(site), path: site_path(site)}])

  @doc "Paths of the console's pages."
  def sites_path, do: Routes.path("/admin/console")

  def add_path, do: Routes.path("/admin/console/add")

  def site_path(%{uuid: uuid}), do: Routes.path("/admin/console/sites/#{uuid}")

  def site_path(%{uuid: uuid}, :settings),
    do: Routes.path("/admin/console/sites/#{uuid}/settings")

  def site_path(%{uuid: uuid}, :team), do: Routes.path("/admin/console/sites/#{uuid}/team")

  def site_path(%{uuid: uuid}, :notices),
    do: Routes.path("/admin/console/sites/#{uuid}/notices")

  def new_org_path, do: Routes.path("/admin/console/orgs/new")

  def org_team_path(%{uuid: uuid}), do: Routes.path("/admin/console/orgs/#{uuid}/team")

  @doc """
  The time zone the signed-in person reads times in: their own, else the site's
  (`PhoenixKit.Utils.TimeZone.for_viewer/1`). Read once when a page mounts.
  """
  @spec time_zone(Phoenix.LiveView.Socket.t()) :: String.t()
  def time_zone(socket), do: TimeZone.for_viewer(current_user(socket))
end
