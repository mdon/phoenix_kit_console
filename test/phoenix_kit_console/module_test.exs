defmodule PhoenixKitConsole.ModuleTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, user_fixture: 0]

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKitConsole.Schemas.Site
  alias PhoenixKitConsole.Sites
  alias PhoenixKitConsole.Test.Repo
  alias PhoenixKitConsole.Web.Components

  test "the pages live in the admin area, behind the console permission" do
    assert %{key: "console"} = PhoenixKitConsole.permission_metadata()

    tabs = PhoenixKitConsole.admin_tabs()

    assert Enum.map(tabs, & &1.path) == [
             "console",
             "console/add",
             "console/link",
             "console/orgs/new",
             "console/orgs/:id/team",
             "console/sites/:id",
             "console/sites/:id/team",
             "console/sites/:id/settings",
             "console/sites/:id/m/:source",
             "console/sites/:id/notices"
           ]

    # In the menu: Console alone; its sites come from `console_children/1`.
    assert tabs |> Enum.filter(&(&1.visible != false)) |> Enum.map(& &1.id) == [:admin_console]
    assert [%{dynamic_children: fun}] = Enum.filter(tabs, &(&1.id == :admin_console))
    assert is_function(fun, 1)

    for tab <- tabs do
      assert %Tab{level: :admin, permission: "console"} = tab
    end

    assert PhoenixKitConsole.user_dashboard_tabs() == []
  end

  test "the sidebar lists the person's sites, each with Overview, Team and Settings" do
    user = user_fixture()
    s = linked_site(user)
    other = linked_site(user_fixture())

    tabs = PhoenixKitConsole.console_children(%{user: user})
    base = "console/sites/#{s.site_id}"

    assert [site | children] = tabs
    assert %Tab{parent: :admin_console, path: ^base, label: "Shop", permission: "console"} = site

    assert Enum.map(children, &{&1.label, &1.path, &1.parent}) == [
             {"Overview", base, site.id},
             {"Team", base <> "/team", site.id},
             {"Settings", base <> "/settings", site.id}
           ]

    refute Enum.any?(tabs, &String.contains?(&1.path, other.site_id))
    assert PhoenixKitConsole.console_children(nil) == []
  end

  test "a site still named PhoenixKit shows its address instead" do
    assert Sites.display_name(%{name: "PhoenixKit", url: "https://a.example"}) ==
             "a.example"

    assert Sites.display_name(%{name: "", url: "http://localhost:4001"}) ==
             "localhost:4001"

    assert Sites.display_name(%{name: "Shop", url: "https://a.example"}) ==
             "Shop"
  end

  test "two sites with the same name keep one order: by the name shown, then by age" do
    user = user_fixture()
    a = linked_site(user)
    b = linked_site(user)

    for {uuid, url} <- [{a.site_id, "https://zeta.example"}, {b.site_id, "https://alpha.example"}] do
      Repo.update_all(
        Ecto.Query.from(s in Site, where: s.uuid == ^uuid),
        set: [name: "PhoenixKit", url: url]
      )
    end

    orders =
      for _ <- 1..5 do
        user |> Sites.list_for_user() |> Enum.map(& &1.site.uuid)
      end

    assert Enum.uniq(orders) == [[b.site_id, a.site_id]]
  end

  test "how long ago, against the page's clock" do
    now = ~U[2026-12-11 12:00:00Z]

    assert Components.ago_text(now, now) == "just now"
    assert Components.ago_text(DateTime.add(now, -37), now) == "37s ago"
    assert Components.ago_text(DateTime.add(now, -125), now) == "2m ago"
    assert Components.ago_text(DateTime.add(now, -7300), now) == "2h ago"
    assert Components.ago_text(DateTime.add(now, -200_000), now) == "2d ago"
    # A clock a little behind the site's: never "-3s ago".
    assert Components.ago_text(DateTime.add(now, 3), now) == "just now"
  end

  test "encrypted_columns/0 names columns that exist, keyed by their primary key" do
    for {table, pk, column} <- PhoenixKitConsole.encrypted_columns() do
      %{rows: rows} =
        Repo.query!(
          "SELECT column_name FROM information_schema.columns WHERE table_name = $1 AND column_name = ANY($2)",
          [table, [pk, column]]
        )

      assert Enum.sort(List.flatten(rows)) == Enum.sort(Enum.uniq([pk, column])),
             "#{table}.#{column} (pk #{pk}) is not a column"
    end

    assert {"phoenix_kit_console_keys", "uuid", "private_key"} in PhoenixKitConsole.encrypted_columns()
  end
end
