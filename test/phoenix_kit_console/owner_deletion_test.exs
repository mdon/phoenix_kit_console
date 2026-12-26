defmodule PhoenixKitConsole.OwnerDeletionTest do
  use PhoenixKitConsole.DataCase, async: false

  import PhoenixKitConsole.ProtocolHelpers

  alias PhoenixKitConsole.{Authz, Migrations, Orgs, Snapshots}
  alias PhoenixKitConsole.Schemas.{LinkRequest, Site, SiteLink}

  test "the last owner's account deletion stops reporting and retires outstanding approvals" do
    s = linked_site()
    other = linked_site()
    operator = user_fixture()
    {:ok, _} = Orgs.add_member(s.org, operator.email, "operator", s.user)
    {:ok, _} = Orgs.invite(s.org, "invite@example.org", "viewer", s.user)
    keys = key_pair()
    {code, request, _} = approved_code(s.user, keys)
    next = token()

    extra = %{
      "items" => %{"core.users" => %{"kind" => "stat", "attention" => "error"}},
      "manifest" => [%{"key" => "core.users", "kind" => "stat"}],
      "manifest_hash" => "m"
    }

    assert {200, _} = check_in(s.link_id, s.keys, s.token, next, extra: extra)
    assert [_] = Snapshots.for_site(s.site_id)

    Repo.delete!(s.user)

    refute Orgs.get_org(s.org.uuid)
    refute Authz.can?(operator, :approve_link, s.org)
    assert Orgs.invites(s.org.uuid) == []
    refute Repo.exists?(from(r in LinkRequest, where: r.org_uuid == ^s.org.uuid))
    assert {404, _} = exchange(code, keys, request)
    assert %Site{status: "unlinked", attention: nil} = Repo.get!(Site, s.site_id)
    assert Snapshots.for_site(s.site_id) == []
    assert {200, %{"status" => "revoked"}} = check_in(s.link_id, s.keys, next, token())
    assert {200, %{"ack" => true}} = check_in(other.link_id, other.keys, other.token, token())
  end

  test "a surviving team owner keeps the sites" do
    s = linked_site()
    other = user_fixture()
    team = Repo.update!(change(s.org, type: "team"))
    {:ok, _} = Orgs.add_member(team, other.email, "owner", s.user)
    Repo.delete!(s.user)
    assert Orgs.role(team.uuid, other.uuid) == "owner"
    assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, token())
  end

  test "rolling back a delete restores the link" do
    s = linked_site()

    assert {:error, :cancelled} =
             Repo.transaction(fn ->
               Repo.delete!(s.user)
               assert Repo.get!(SiteLink, s.link_id).status == "revoked"
               Repo.rollback(:cancelled)
             end)

    assert Orgs.role(s.org.uuid, s.user.uuid) == "owner"
    assert {200, %{"ack" => true}} = check_in(s.link_id, s.keys, s.token, token())
  end

  test "the owner trigger installs and rolls back in the selected schema" do
    assert Migrations.current_version() == 11
    assert Migrations.migrated_version_runtime() == 11
    Repo.query!("CREATE SCHEMA console_prefix")
    Repo.query!("CREATE TABLE console_prefix.phoenix_kit_console_memberships (role text)")

    for sql <-
          Migrations.up_v7_statements("console_prefix") ++
            Migrations.down_v7_statements("console_prefix"),
        do: Repo.query!(sql)

    assert [[nil]] =
             Repo.query!(
               "SELECT to_regprocedure('console_prefix.phoenix_kit_console_retire_ownerless_org()')::text"
             ).rows
  end
end
