defmodule PhoenixKitConsole.Schemas.Site do
  @moduledoc """
  A site an organisation follows (`phoenix_kit_console_sites`): the stable thing. Backups,
  hosting and history attach here; keys and tokens belong to its links
  (`PhoenixKitConsole.Schemas.SiteLink`).

  `status`: `pending` (linked, not yet checked in), `active`, `forked`, `quarantined`,
  `unlinked` (a tombstone kept for references), `provisioning` (created by a service, later).
  Whether an active site is online or stale is computed from its link's last check-in.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_sites" do
    field(:name, :string)
    field(:url, :string)
    field(:status, :string, default: "pending")
    field(:attention, :string)
    field(:ops_attention, :string)
    field(:created_via, :string, default: "admin_link")
    field(:service_key, :string)
    field(:phoenix_kit_version, :string)
    field(:last_seen_at, :utc_datetime)
    field(:unlinked_at, :utc_datetime)
    field(:live_wanted_until, :utc_datetime)
    field(:alerts_enabled, :boolean, default: true)
    # Notices from the site (`PhoenixKitConsole.Notices`): the owners' controls.
    field(:notices_mode, :string, default: "allow")
    field(:notices_min_level, :string, default: "warning")
    field(:notices_held_until, :utc_datetime)

    belongs_to(:org, PhoenixKitConsole.Schemas.Org,
      foreign_key: :org_uuid,
      references: :uuid,
      type: UUIDv7
    )

    has_many(:links, PhoenixKitConsole.Schemas.SiteLink,
      foreign_key: :site_uuid,
      references: :uuid
    )

    timestamps(type: :utc_datetime)
  end
end
