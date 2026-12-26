defmodule PhoenixKitConsole.Schemas.NoticeEvent do
  @moduledoc """
  One notice a site sent, as it was applied (`phoenix_kit_console_notice_events`): its id
  and per-link `seq` (unique per link and id, so a resent check-in stores nothing twice),
  its key, state (`open` or `resolved`), level and cleaned text, the site's own time as it
  said it (`reported_at`, never used for anything) and the console's (`received_at`).
  `notice_uuid` is the incident it applied to (nil for a resolve of nothing open).
  """
  use Ecto.Schema
  use PhoenixKit.SchemaPrefix

  @type t :: %__MODULE__{}

  @primary_key {:uuid, UUIDv7, autogenerate: true}

  schema "phoenix_kit_console_notice_events" do
    field(:site_uuid, UUIDv7)
    field(:notice_uuid, UUIDv7)
    field(:link_uuid, UUIDv7)
    field(:event_id, :string)
    field(:seq, :integer)
    field(:event_key, :string)
    field(:state, :string)
    field(:level, :string)
    field(:title, :string)
    field(:message, :string)
    field(:reported_at, :string)
    field(:received_at, :utc_datetime)
  end
end
