defmodule PhoenixKitConsole.Web.NoticesLiveTest do
  @moduledoc "The Notices tab, the strip above every tab, the sidebar child and the site list."
  use PhoenixKitConsole.LiveCase, async: false

  import PhoenixKitConsole.ProtocolHelpers, only: [linked_site: 1, check_in: 5, token: 0]

  alias PhoenixKitConsole.{Alerts, Orgs}
  alias PhoenixKitConsole.Schemas.{Notice, Site}
  alias PhoenixKitConsole.Test.Repo

  defp sign_in(conn, user),
    do: put_test_scope(conn, fake_scope(user_uuid: user.uuid, email: user.email))

  defp send_notices(s, notices) do
    next = token()

    {200, _} = check_in(s.link_id, s.keys, s.token, next, extra: %{"notices" => notices})

    %{s | token: next}
  end

  defp event(key, n, attrs \\ []) do
    Map.merge(
      %{
        "id" => "evt_#{String.replace(key, ".", "_")}_#{n}_abcdefgh",
        "seq" => n,
        "key" => key,
        "state" => "open",
        "level" => "critical",
        "title" => "Shelly signed out all accounts",
        "message" => "Boilers can't be controlled."
      },
      Map.new(attrs, fn {k, v} -> {Atom.to_string(k), v} end)
    )
  end

  defp path(s, tail), do: "/admin/console/sites/#{s.site_id}" <> tail

  test "the tab shows the site's words as plain text, under its host", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    s =
      send_notices(s, [
        event("k.a", 1,
          title: "<script>alert(1)</script> see https://evil.example",
          message: "Line one\nSign in at <a href=\"https://evil.example\">here</a>"
        )
      ])

    {:ok, view, html} = live(sign_in(conn, user), path(s, "/notices"))
    assert has_element?(view, "#notices-list")
    assert html =~ "From shop.example"
    refute html =~ "<script>alert(1)"
    assert html =~ "&lt;script&gt;"
    refute html =~ ~s(href="https://evil.example")
    assert html =~ "whitespace-pre-line"
  end

  test "an empty tab says how a site sends one", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)
    {:ok, _view, html} = live(sign_in(conn, user), path(s, "/notices"))
    assert html =~ "notices-empty"
    assert html =~ "PhoenixKit.ConsoleAgent.notify(&quot;shelly.signed_out&quot;"
  end

  test "open critical and warning notices show in the strip on every tab; info doesn't", %{
    conn: conn
  } do
    user = user_fixture()
    s = linked_site(user)
    :ok = PhoenixKitConsole.Notices.configure(Repo.get!(Site, s.site_id), user, min_level: "info")

    s =
      send_notices(s, [
        event("k.a", 1),
        event("k.b", 2, level: "info", title: "Just so you know")
      ])

    conn = sign_in(conn, user)

    for tail <- ["", "/settings", "/notices"] do
      {:ok, view, _} = live(conn, path(s, tail))
      assert view |> element("#alert-strip", "Shelly signed out all accounts") |> has_element?()
      refute view |> element("#alert-strip", "Just so you know") |> has_element?()
    end
  end

  test "the sidebar has a Notices child once the site sent one or said it can", %{conn: conn} do
    user = user_fixture()
    s = linked_site(user)

    labels = fn ->
      %{user: %{uuid: user.uuid}} |> PhoenixKitConsole.console_children() |> Enum.map(& &1.label)
    end

    refute "Notices" in labels.()

    _s = send_notices(s, [event("k.a", 1)])
    assert "Notices" in labels.()
    _ = conn
  end

  test "an owner sets the mode and minimum level, dismisses and deletes", %{conn: conn} do
    user = user_fixture()
    s = send_notices(linked_site(user), [event("k.a", 1)])
    {:ok, view, _} = live(sign_in(conn, user), path(s, "/notices"))

    view
    |> form("#notices-settings-form", %{"mode" => "allow", "min_level" => "critical"})
    |> render_change()

    assert Repo.get!(Site, s.site_id).notices_min_level == "critical"

    [n] = Repo.all(Notice)
    view |> element("#notice-dismiss-#{n.uuid}") |> render_click()
    assert Repo.get!(Notice, n.uuid).state == "dismissed"
    refute has_element?(view, "#notice-dismiss-#{n.uuid}")

    view |> element("#notices-delete-closed") |> render_click()
    assert Repo.all(Notice) == []

    view |> form("#notices-settings-form", %{"mode" => "block"}) |> render_change()
    assert Repo.get!(Site, s.site_id).notices_mode == "block"
    assert has_element?(view, "#notices-blocked")
  end

  test "a change of one field writes only it: another owner's block stays", %{conn: conn} do
    user = user_fixture()
    s = send_notices(linked_site(user), [event("k.a", 1)])
    {:ok, view, _} = live(sign_in(conn, user), path(s, "/notices"))

    # Another owner blocks the site meanwhile; this page still shows "allow".
    :ok = PhoenixKitConsole.Notices.configure(Repo.get!(Site, s.site_id), user, mode: "block")

    render_change(view, "notices_settings", %{
      "_target" => ["min_level"],
      "mode" => "allow",
      "min_level" => "critical"
    })

    site = Repo.get!(Site, s.site_id)
    assert site.notices_mode == "block"
    assert site.notices_min_level == "critical"
  end

  test "with storage full, an owner is offered to delete what no card shows", %{conn: conn} do
    Application.put_env(:phoenix_kit_console, :notices_stored_per_site, 1)
    on_exit(fn -> Application.delete_env(:phoenix_kit_console, :notices_stored_per_site) end)
    user = user_fixture()
    # A resolve of nothing open: an event with no incident.
    s = send_notices(linked_site(user), [event("k.a", 1, state: "resolved", title: nil)])
    {:ok, view, _} = live(sign_in(conn, user), path(s, "/notices"))
    assert has_element?(view, "#notices-full")
    view |> element("#notices-delete-closed") |> render_click()
    refute has_element?(view, "#notices-full")
  end

  test "an operator dismisses and mutes, without the owners' box; a viewer neither", %{conn: conn} do
    owner = user_fixture()
    s = send_notices(linked_site(owner), [event("k.a", 1)])
    team = Repo.update!(Ecto.Changeset.change(s.org, type: "team"))
    operator = user_fixture()
    viewer = user_fixture()
    {:ok, _} = Orgs.add_member(team, operator.email, "operator", owner)
    {:ok, _} = Orgs.add_member(team, viewer.email, "viewer", owner)
    [n] = Repo.all(Notice)

    {:ok, view, _} = live(sign_in(conn, operator), path(s, "/notices"))
    refute has_element?(view, "#notices-owner")
    refute has_element?(view, "#notice-delete-#{n.uuid}")
    assert render_click(view, "notices_settings", %{"mode" => "block"}) =~ "Only an owner"
    assert Repo.get!(Site, s.site_id).notices_mode == "allow"
    assert render_click(view, "delete_notice", %{"id" => n.uuid}) =~ "Only an owner"

    view |> element("#notices-mute") |> render_click()
    assert Alerts.muted?(s.site_id, operator.uuid, "notices")
    refute Alerts.muted?(s.site_id, operator.uuid, "alerts")

    {:ok, view, _} = live(sign_in(conn, viewer), path(s, "/notices"))
    refute has_element?(view, "#notice-dismiss-#{n.uuid}")
    refute has_element?(view, "#notices-mute")
    assert render_click(view, "dismiss_notice", %{"id" => n.uuid}) =~ "Only owners and operators"
    assert render_click(view, "toggle_notices_mute", %{}) =~ "Only owners and operators"
    assert Repo.get!(Notice, n.uuid).state == "open"
  end

  test "the site list shows open notices across sites, and a badge per site", %{conn: conn} do
    user = user_fixture()
    s = send_notices(linked_site(user), [event("k.a", 1, title: "Boilers offline")])
    {:ok, view, _} = live(sign_in(conn, user), "/admin/console")

    assert view |> element("#open-notices", "Boilers offline") |> has_element?()
    assert view |> element("#site-notices-#{s.site_id}", "1 open notice") |> has_element?()
  end
end
