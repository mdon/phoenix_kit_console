defmodule PhoenixKitConsole.Schemas.AlertMute do
  @moduledoc """
  A person who muted one site (`phoenix_kit_console_alert_mutes`): its "stopped checking in"
  alert (`kind: "alerts"`) or its notices (`kind: "notices"`), each on its own, so muting a
  noisy site's notices never silences the one signal a dead site still gives. No foreign
  key to the account (like `created_by_uuid`); the row goes with the site.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_alert_mutes" do
    field(:user_uuid, UUIDv7)
    field(:kind, :string, default: "alerts")

    belongs_to(:site, PhoenixKitConsole.Schemas.Site,
      foreign_key: :site_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime, updated_at: false)
  end
end
