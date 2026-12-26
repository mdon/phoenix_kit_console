defmodule PhoenixKitConsole.Schemas.Notice do
  @moduledoc """
  One incident a site told the console about (`phoenix_kit_console_notices`,
  `PhoenixKitConsole.Notices`): opened by the first notice of its key, updated by the
  next ones while it is open (`title` and `message` are the latest, `first_title` and
  `first_message` the first, `occurrences` how many distinct notices said so), closed by
  the site (`resolved`) or by someone on the console (`dismissed`). At most one is open per
  site and key; a notice of that key after it closed opens a new one. Every notice applied
  to it is kept as a `PhoenixKitConsole.Schemas.NoticeEvent`.

  `delivery` says what became of its notification: `pending`, `sent`, `below_level` (under
  the owners' minimum level), `held` (the site was over its limits), `cooldown` (re-opened
  within 15 minutes of the key's last notice; the sweep sends it if still open), `muted`
  (alerts of the site off). Times are the console's, never the site's.

  Kept until someone deletes it by hand or the site's data goes.
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_notices" do
    field(:link_uuid, UUIDv7)
    field(:event_key, :string)
    field(:level, :string)
    field(:title, :string)
    field(:message, :string)
    field(:first_title, :string)
    field(:first_message, :string)
    field(:resolution_message, :string)
    field(:state, :string, default: "open")
    field(:occurrences, :integer, default: 1)
    field(:first_at, :utc_datetime)
    field(:last_at, :utc_datetime)
    field(:resolved_at, :utc_datetime)
    field(:dismissed_at, :utc_datetime)
    field(:dismissed_by_uuid, UUIDv7)
    field(:delivery, :string, default: "pending")
    field(:notified_level, :string)
    field(:notified_at, :utc_datetime)
    field(:notify_after, :utc_datetime)

    belongs_to(:site, PhoenixKitConsole.Schemas.Site,
      foreign_key: :site_uuid,
      references: :uuid,
      type: UUIDv7
    )

    timestamps(type: :utc_datetime)
  end
end
