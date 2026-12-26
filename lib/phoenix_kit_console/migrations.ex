defmodule PhoenixKitConsole.Migrations do
  @moduledoc """
  Versioned migration coordinator for `phoenix_kit_console`, returned from
  `PhoenixKitConsole.migration_module/0`. `mix phoenix_kit.update` compares
  `migrated_version_runtime/1` with `current_version/0` and, when behind, generates a host
  migration that calls `up/1` here (honouring the host's `--prefix`).

  The version is a `COMMENT ON TABLE` on `phoenix_kit_console_orgs`.

  Versions:

    * `0`: not installed
    * `1`: organisations, memberships, sites, site links, link requests, nonces and org
      services and the console's own signing key (`phoenix_kit_console_*`), UUIDv7
      primary keys
    * `2`: what sites share (phase 2): `manifest` / `manifest_hash` on site links,
      `attention` and `ops_attention` on sites, and `phoenix_kit_console_snapshots`, the latest value of each
      item per site (`encoding` says how `body` is stored: `json`, or `enc:v1` for items
      that carry personal data)
    * `3`: live view (phase 4): `live_wanted_until` on sites (until when someone wants the
      site live), and on site links what the wake-up calls did (`wake_sent_at`,
      `wake_ok_at`, `wake_failures`) and the live socket (`live_connected_at`,
      `live_seen_at`, `live_fence`)
    * `4`: the three team levels: `admin` memberships become `operator`, `member` ones
      `viewer` (owner unchanged)
    * `5`: invitations (`phoenix_kit_console_invites`): an email and a level, until the
      account with that confirmed email opens the console and joins
    * `6`: indexes for the periodic clean-up and the approval limit: snapshots by
      `updated_at`, sites by `(status, inserted_at)`, link requests by
      `(approved_by_uuid, inserted_at)`
    * `7`: retire an organisation when deleting an account removes its last owner
    * `8`: history (`phoenix_kit_console_history`: numeric values over time in 5-minute,
      hourly and daily buckets, `PhoenixKitConsole.History`), what the last check-in's
      payload came to on site links (`payload_note`, `payload_note_at`), and the
      owner-deletion trigger deletes history too
    * `9`: who started an organisation (`created_by_uuid` on orgs, no foreign key: it
      outlives the account), so the per-person limit on new organisations counts what a
      person started whatever became of their membership since
    * `10`: alerts. `phoenix_kit_console_alerts` (one row per site and alert: an item a site
      marks `notify`, or one of the console's own, with its state and current incident),
      `phoenix_kit_console_alert_mutes` (a person who muted a site's alerts),
      `alerts_enabled` on sites (the owners' switch), and every link's
      `manifest_hash` cleared, so each site sends its manifest once more and `notify`,
      which an older console dropped, reaches this one. The owner-deletion trigger deletes
      alerts and mutes too
    * `11`: notices a site sends (`PhoenixKitConsole.Notices`):
      `phoenix_kit_console_notices` (one row per incident, at most one open per site and
      key) and `phoenix_kit_console_notice_events` (every event applied, unique per link and
      event id); `notices_mode`, `notices_min_level` and `notices_held_until` on sites; a
      `kind` on mutes (`alerts` or `notices`). The alerts of `notify` items and "not
      reported" are gone, and their rows with them (only "stopped checking in" stays). The
      owner-deletion trigger deletes notices too

  Every statement is schema-qualified with the prefix, index names are bare, and existence
  checks are anchored to the target schema.
  """

  use Ecto.Migration

  alias PhoenixKit.Migrations.Postgres.Helpers

  @initial_version 1
  @current_version 11
  @default_prefix "public"
  @version_table "phoenix_kit_console_orgs"

  @type opts :: keyword() | map()

  @doc "The version this code expects the schema to be at."
  @spec current_version() :: pos_integer()
  def current_version, do: @current_version

  @doc "The table whose comment carries the version marker."
  @spec version_table() :: String.t()
  def version_table, do: @version_table

  @doc "Run every step up to (and including) the target version. Migration context only."
  @spec up(opts()) :: :ok
  def up(opts \\ []) do
    opts = with_defaults(opts, @current_version)
    initial = migrated_version(opts)

    cond do
      initial == 0 -> change(@initial_version..opts.version, :up, opts)
      initial < opts.version -> change((initial + 1)..opts.version, :up, opts)
      true -> :ok
    end

    :ok
  end

  @doc "Roll back to the target version (default 0, everything). Migration context only."
  @spec down(opts()) :: :ok
  def down(opts \\ []) do
    opts = with_defaults(opts, 0)
    current = migrated_version(opts)
    target = Map.get(opts, :version, 0)

    if current > target, do: change(current..(target + 1)//-1, :down, opts)

    :ok
  end

  @doc "The installed version (0 if absent). Migration context only."
  @spec migrated_version(opts()) :: non_neg_integer()
  def migrated_version(opts \\ []) do
    opts = with_defaults(opts, @initial_version)
    read_version(repo(), opts.escaped_prefix)
  end

  @doc "The installed version, read through PhoenixKit's repo (Mix tasks, runtime)."
  @spec migrated_version_runtime(opts()) :: non_neg_integer()
  def migrated_version_runtime(opts \\ []) do
    opts = with_defaults(opts, @initial_version)
    read_version(PhoenixKit.RepoHelper.repo(), opts.escaped_prefix)
  rescue
    _ -> 0
  end

  @doc false
  def up_v1_statements(prefix) do
    p = prefix <> "."
    id = Helpers.uuid_v7_call(prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_orgs (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        org_uuid uuid NOT NULL DEFAULT #{id},
        slug varchar(80) NOT NULL,
        name varchar(200) NOT NULL,
        type varchar(20) NOT NULL DEFAULT 'team',
        status varchar(20) NOT NULL DEFAULT 'active',
        billing_email varchar(320),
        deleted_at timestamp(0) without time zone,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_orgs_slug_index ON #{p}phoenix_kit_console_orgs (slug)",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_orgs_org_uuid_index ON #{p}phoenix_kit_console_orgs (org_uuid)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_memberships (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        org_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_orgs(uuid) ON DELETE CASCADE,
        user_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_users(uuid) ON DELETE CASCADE,
        role varchar(32) NOT NULL,
        invited_by_uuid uuid REFERENCES #{p}phoenix_kit_users(uuid) ON DELETE SET NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_memberships_org_user_index ON #{p}phoenix_kit_console_memberships (org_uuid, user_uuid)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_memberships_user_index ON #{p}phoenix_kit_console_memberships (user_uuid)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_sites (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        org_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_orgs(uuid) ON DELETE RESTRICT,
        name varchar(200) NOT NULL,
        url text,
        status varchar(32) NOT NULL DEFAULT 'pending',
        created_via varchar(32) NOT NULL DEFAULT 'admin_link',
        service_key varchar(64),
        phoenix_kit_version varchar(40),
        last_seen_at timestamp(0) without time zone,
        unlinked_at timestamp(0) without time zone,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_sites_org_index ON #{p}phoenix_kit_console_sites (org_uuid)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_site_links (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        public_key text,
        key_id varchar(32),
        bound_url text,
        status varchar(32) NOT NULL DEFAULT 'pending',
        head_hash varchar(64),
        prev_head_hash varchar(64),
        candidate_presented_hash varchar(64),
        candidate_next_hash varchar(64),
        accepted_presented_hash varchar(64),
        fork_detected_at timestamp(0) without time zone,
        quarantined_at timestamp(0) without time zone,
        last_check_in_at timestamp(0) without time zone,
        last_ip varchar(64),
        last_delay integer NOT NULL DEFAULT 60,
        capabilities jsonb NOT NULL DEFAULT '{}'::jsonb,
        site_info jsonb NOT NULL DEFAULT '{}'::jsonb,
        activated_at timestamp(0) without time zone,
        revoked_at timestamp(0) without time zone,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_site_links_site_index ON #{p}phoenix_kit_console_site_links (site_uuid)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_link_requests (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        org_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_orgs(uuid) ON DELETE CASCADE,
        approved_by_uuid uuid REFERENCES #{p}phoenix_kit_users(uuid) ON DELETE SET NULL,
        code_hash varchar(64) NOT NULL,
        public_key text NOT NULL,
        site_url text NOT NULL,
        callback text NOT NULL,
        name varchar(200),
        status varchar(20) NOT NULL DEFAULT 'approved',
        link_uuid uuid REFERENCES #{p}phoenix_kit_console_site_links(uuid) ON DELETE SET NULL,
        expires_at timestamp(0) without time zone NOT NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_link_requests_code_hash_index ON #{p}phoenix_kit_console_link_requests (code_hash)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_nonces (
        link_key varchar(80) NOT NULL,
        nonce varchar(64) NOT NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        PRIMARY KEY (link_key, nonce)
      )
      """,
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_nonces_inserted_at_index ON #{p}phoenix_kit_console_nonces (inserted_at)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_org_services (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        org_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_orgs(uuid) ON DELETE CASCADE,
        service_key varchar(64) NOT NULL,
        enabled_by_uuid uuid REFERENCES #{p}phoenix_kit_users(uuid) ON DELETE SET NULL,
        enabled_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        config jsonb NOT NULL DEFAULT '{}'::jsonb,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_org_services_org_key_index ON #{p}phoenix_kit_console_org_services (org_uuid, service_key)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_keys (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        key_id varchar(32) NOT NULL,
        public_key text NOT NULL,
        private_key text NOT NULL,
        status varchar(20) NOT NULL DEFAULT 'active',
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_keys_one_active_index ON #{p}phoenix_kit_console_keys (status) WHERE status = 'active'"
    ]
  end

  @doc false
  # V2 (phase 2): what sites share. The manifest of a link's enabled items, the latest
  # snapshot of each item per site, and a site's attention (the worst of its items).
  def up_v2_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."
    id = Helpers.uuid_v7_call(prefix)

    [
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS manifest jsonb NOT NULL DEFAULT '[]'::jsonb",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS manifest_hash varchar(64)",
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS attention varchar(10)",
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS ops_attention varchar(10)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_snapshots (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        item_key varchar(120) NOT NULL,
        kind varchar(20) NOT NULL,
        encoding varchar(16) NOT NULL DEFAULT 'json',
        body text,
        attention varchar(10),
        sensitivity varchar(10) NOT NULL DEFAULT 'business',
        error text,
        collected_at timestamp(0) without time zone,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      # For a database that ran this version before the column was added to it (dev boxes).
      "ALTER TABLE #{p}phoenix_kit_console_snapshots ADD COLUMN IF NOT EXISTS sensitivity varchar(10) NOT NULL DEFAULT 'business'",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_snapshots_site_item_index ON #{p}phoenix_kit_console_snapshots (site_uuid, item_key)"
    ]
  end

  @doc false
  def down_v2_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      "DROP TABLE IF EXISTS #{p}phoenix_kit_console_snapshots",
      "ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS ops_attention",
      "ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS attention",
      "ALTER TABLE #{p}phoenix_kit_console_site_links DROP COLUMN IF EXISTS manifest_hash",
      "ALTER TABLE #{p}phoenix_kit_console_site_links DROP COLUMN IF EXISTS manifest"
    ]
  end

  @doc false
  # V3 (phase 4): live view. When someone last wanted a site live (the viewer lease), and
  # per link what the wake-up calls and the live socket did.
  def up_v3_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS live_wanted_until timestamp(0) without time zone",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS wake_sent_at timestamp(0) without time zone",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS wake_ok_at timestamp(0) without time zone",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS wake_failures integer NOT NULL DEFAULT 0",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS live_connected_at timestamp(0) without time zone",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS live_seen_at timestamp(0) without time zone",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS live_fence bigint NOT NULL DEFAULT 0"
    ]
  end

  @doc false
  def down_v3_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    ["ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS live_wanted_until"] ++
      for column <-
            ~w(live_fence live_seen_at live_connected_at wake_failures wake_ok_at wake_sent_at) do
        "ALTER TABLE #{p}phoenix_kit_console_site_links DROP COLUMN IF EXISTS #{column}"
      end
  end

  @doc false
  def up_v4_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    t = prefix <> ".phoenix_kit_console_memberships"

    [
      "UPDATE #{t} SET role = 'operator' WHERE role = 'admin'",
      "UPDATE #{t} SET role = 'viewer' WHERE role = 'member'"
    ]
  end

  @doc false
  def down_v4_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    t = prefix <> ".phoenix_kit_console_memberships"

    [
      "UPDATE #{t} SET role = 'admin' WHERE role = 'operator'",
      "UPDATE #{t} SET role = 'member' WHERE role = 'viewer'"
    ]
  end

  @doc false
  def up_v5_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."
    id = Helpers.uuid_v7_call(prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_invites (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        org_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_orgs(uuid) ON DELETE CASCADE,
        email varchar(255) NOT NULL,
        role varchar(32) NOT NULL,
        invited_by_uuid uuid REFERENCES #{p}phoenix_kit_users(uuid) ON DELETE SET NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_invites_org_email_index ON #{p}phoenix_kit_console_invites (org_uuid, email)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_invites_email_index ON #{p}phoenix_kit_console_invites (email)"
    ]
  end

  @doc false
  def down_v5_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    ["DROP TABLE IF EXISTS #{prefix}.phoenix_kit_console_invites"]
  end

  @doc false
  def up_v6_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_snapshots_updated_at_index ON #{p}phoenix_kit_console_snapshots (updated_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_sites_status_inserted_at_index ON #{p}phoenix_kit_console_sites (status, inserted_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_link_requests_approved_by_index ON #{p}phoenix_kit_console_link_requests (approved_by_uuid, inserted_at)"
    ]
  end

  @doc false
  def down_v6_statements(prefix) do
    Helpers.validate_prefix!(prefix)

    [
      "DROP INDEX IF EXISTS #{prefix}.phoenix_kit_console_link_requests_approved_by_index",
      "DROP INDEX IF EXISTS #{prefix}.phoenix_kit_console_sites_status_inserted_at_index",
      "DROP INDEX IF EXISTS #{prefix}.phoenix_kit_console_snapshots_updated_at_index"
    ]
  end

  # Core's before_user_delete hook runs outside the deletion transaction. The
  # membership cascade runs inside it, so a failed account deletion cannot revoke
  # sites. The trigger takes the organisation's row lock, as approvals, exchanges and team
  # changes do, but after the membership row; a team change to that same membership at that
  # moment can deadlock, and PostgreSQL then aborts one of the two (a retry succeeds).
  @doc false
  def up_v7_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> ".phoenix_kit_console_"

    [
      retire_function(prefix, false),
      drop_owner_trigger(prefix),
      """
      CREATE TRIGGER phoenix_kit_console_owner_deleted
        AFTER DELETE ON #{p}memberships
        FOR EACH ROW WHEN (OLD.role = 'owner')
        EXECUTE FUNCTION #{p}retire_ownerless_org()
      """
    ]
  end

  @doc false
  # V8: history and the payload note. The trigger function of V7 is replaced so retiring an
  # organisation also deletes its sites' history; down restores V7's.
  def up_v8_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."
    id = Helpers.uuid_v7_call(prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_history (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        item_key varchar(120) NOT NULL,
        resolution smallint NOT NULL,
        bucket timestamp(0) without time zone NOT NULL,
        last double precision NOT NULL,
        min double precision NOT NULL,
        max double precision NOT NULL,
        sum double precision NOT NULL,
        count integer NOT NULL,
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_history_point_index ON #{p}phoenix_kit_console_history (site_uuid, item_key, resolution, bucket)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_history_age_index ON #{p}phoenix_kit_console_history (resolution, bucket)",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS payload_note varchar(200)",
      "ALTER TABLE #{p}phoenix_kit_console_site_links ADD COLUMN IF NOT EXISTS payload_note_at timestamp(0) without time zone",
      retire_function(prefix, true)
    ]
  end

  @doc false
  # V9: who started an organisation. No foreign key: the count of what a person started
  # must not lose rows when an account goes, and nothing joins on it.
  def up_v9_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      "ALTER TABLE #{p}phoenix_kit_console_orgs ADD COLUMN IF NOT EXISTS created_by_uuid uuid",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_orgs_created_by_index ON #{p}phoenix_kit_console_orgs (created_by_uuid, inserted_at)",
      # Organisations made before V9: their starter is the owner nobody invited (the
      # count before V9), so the hour around an upgrade is no fresh start.
      """
      UPDATE #{p}phoenix_kit_console_orgs o SET created_by_uuid = m.user_uuid
      FROM #{p}phoenix_kit_console_memberships m
      WHERE o.created_by_uuid IS NULL AND o.type = 'team' AND m.org_uuid = o.uuid
        AND m.role = 'owner' AND m.invited_by_uuid IS NULL
      """
    ]
  end

  @doc false
  def down_v9_statements(prefix) do
    Helpers.validate_prefix!(prefix)

    [
      "DROP INDEX IF EXISTS #{prefix}.phoenix_kit_console_orgs_created_by_index",
      "ALTER TABLE #{prefix}.phoenix_kit_console_orgs DROP COLUMN IF EXISTS created_by_uuid"
    ]
  end

  @doc false
  # V10: alerts and mutes, the owners' switch, and a fresh manifest from every site (the
  # `notify` field is new: a console before V10 stored manifests without it and
  # acknowledged their hashes, so without this a site would never send it again).
  def up_v10_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."
    id = Helpers.uuid_v7_call(prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_alerts (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        link_uuid uuid,
        alert_key varchar(160) NOT NULL,
        source varchar(10) NOT NULL DEFAULT 'item',
        threshold varchar(10) NOT NULL DEFAULT 'error',
        state varchar(12) NOT NULL DEFAULT 'ok',
        bad_count integer NOT NULL DEFAULT 0,
        good_count integer NOT NULL DEFAULT 0,
        generation integer NOT NULL DEFAULT 0,
        last_observed_at timestamp(0) without time zone,
        last_attempt_at timestamp(0) without time zone,
        opened_at timestamp(0) without time zone,
        confirmed_at timestamp(0) without time zone,
        closed_at timestamp(0) without time zone,
        close_reason varchar(20),
        notified_at timestamp(0) without time zone,
        notified_generation integer,
        pending_notice_after timestamp(0) without time zone,
        suppressed_count integer NOT NULL DEFAULT 0,
        incidents_total integer NOT NULL DEFAULT 0,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_alerts_key_index ON #{p}phoenix_kit_console_alerts (site_uuid, alert_key)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_alerts_state_index ON #{p}phoenix_kit_console_alerts (state)",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_alert_mutes (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        user_uuid uuid NOT NULL,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now()
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_alert_mutes_index ON #{p}phoenix_kit_console_alert_mutes (site_uuid, user_uuid)",
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS alerts_enabled boolean NOT NULL DEFAULT true",
      "UPDATE #{p}phoenix_kit_console_site_links SET manifest_hash = NULL WHERE manifest_hash IS NOT NULL",
      retire_function(prefix, true, true)
    ]
  end

  @doc false
  def down_v10_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      retire_function(prefix, true),
      "ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS alerts_enabled",
      "DROP TABLE IF EXISTS #{p}phoenix_kit_console_alert_mutes",
      "DROP TABLE IF EXISTS #{p}phoenix_kit_console_alerts"
    ]
  end

  @doc false
  # V11: notices a site sends (`PhoenixKitConsole.Notices`): incidents and every event
  # applied to them, the owners' controls on sites, and a kind on mutes (a person mutes a
  # site's notices and its "stopped checking in" alert separately). The alerts of items
  # (`notify`) and "not reported" are gone: their rows are kept, closed as `retired`.
  def up_v11_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."
    id = Helpers.uuid_v7_call(prefix)

    [
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_notices (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        link_uuid uuid,
        event_key varchar(80) NOT NULL,
        level varchar(10) NOT NULL,
        title varchar(120) NOT NULL,
        message text,
        first_title varchar(120) NOT NULL,
        first_message text,
        resolution_message text,
        state varchar(10) NOT NULL DEFAULT 'open',
        occurrences bigint NOT NULL DEFAULT 1,
        first_at timestamp(0) without time zone NOT NULL,
        last_at timestamp(0) without time zone NOT NULL,
        resolved_at timestamp(0) without time zone,
        dismissed_at timestamp(0) without time zone,
        dismissed_by_uuid uuid,
        delivery varchar(12) NOT NULL DEFAULT 'pending',
        notified_level varchar(10),
        notified_at timestamp(0) without time zone,
        notify_after timestamp(0) without time zone,
        inserted_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        updated_at timestamp(0) without time zone NOT NULL DEFAULT now(),
        CONSTRAINT phoenix_kit_console_notices_level_check CHECK (level IN ('info', 'warning', 'critical')),
        CONSTRAINT phoenix_kit_console_notices_state_check CHECK (state IN ('open', 'resolved', 'dismissed'))
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_notices_open_index ON #{p}phoenix_kit_console_notices (site_uuid, event_key) WHERE state = 'open'",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_notices_site_index ON #{p}phoenix_kit_console_notices (site_uuid, state, last_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_notices_due_index ON #{p}phoenix_kit_console_notices (notify_after) WHERE notify_after IS NOT NULL",
      """
      CREATE TABLE IF NOT EXISTS #{p}phoenix_kit_console_notice_events (
        uuid uuid PRIMARY KEY DEFAULT #{id},
        site_uuid uuid NOT NULL REFERENCES #{p}phoenix_kit_console_sites(uuid) ON DELETE CASCADE,
        notice_uuid uuid REFERENCES #{p}phoenix_kit_console_notices(uuid) ON DELETE CASCADE,
        link_uuid uuid NOT NULL,
        event_id varchar(64) NOT NULL,
        seq bigint NOT NULL,
        event_key varchar(80) NOT NULL,
        state varchar(10) NOT NULL,
        level varchar(10) NOT NULL,
        title varchar(120),
        message text,
        reported_at varchar(40),
        received_at timestamp(0) without time zone NOT NULL,
        CONSTRAINT phoenix_kit_console_notice_events_seq_check CHECK (seq > 0)
      )
      """,
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_notice_events_id_index ON #{p}phoenix_kit_console_notice_events (link_uuid, event_id)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_notice_events_key_index ON #{p}phoenix_kit_console_notice_events (link_uuid, event_key, seq)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_notice_events_site_index ON #{p}phoenix_kit_console_notice_events (site_uuid, received_at)",
      "CREATE INDEX IF NOT EXISTS phoenix_kit_console_notice_events_notice_index ON #{p}phoenix_kit_console_notice_events (notice_uuid)",
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS notices_mode varchar(10) NOT NULL DEFAULT 'allow'",
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS notices_min_level varchar(10) NOT NULL DEFAULT 'warning'",
      "ALTER TABLE #{p}phoenix_kit_console_sites ADD COLUMN IF NOT EXISTS notices_held_until timestamp(0) without time zone",
      "ALTER TABLE #{p}phoenix_kit_console_alert_mutes ADD COLUMN IF NOT EXISTS kind varchar(10) NOT NULL DEFAULT 'alerts'",
      "DROP INDEX IF EXISTS #{p}phoenix_kit_console_alert_mutes_index",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_alert_mutes_kind_index ON #{p}phoenix_kit_console_alert_mutes (site_uuid, user_uuid, kind)",
      # Item alerts are gone: their rows are kept, closed (nothing reads them again).
      "UPDATE #{p}phoenix_kit_console_alerts SET state = 'closed', close_reason = 'retired', closed_at = COALESCE(closed_at, now()), pending_notice_after = NULL WHERE alert_key <> 'console.stale' AND state <> 'closed'",
      retire_function(prefix, true, true, true)
    ]
  end

  @doc false
  def down_v11_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      retire_function(prefix, true, true),
      "DELETE FROM #{p}phoenix_kit_console_alert_mutes WHERE kind <> 'alerts'",
      "DROP INDEX IF EXISTS #{p}phoenix_kit_console_alert_mutes_kind_index",
      "ALTER TABLE #{p}phoenix_kit_console_alert_mutes DROP COLUMN IF EXISTS kind",
      "CREATE UNIQUE INDEX IF NOT EXISTS phoenix_kit_console_alert_mutes_index ON #{p}phoenix_kit_console_alert_mutes (site_uuid, user_uuid)",
      "ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS notices_held_until",
      "ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS notices_min_level",
      "ALTER TABLE #{p}phoenix_kit_console_sites DROP COLUMN IF EXISTS notices_mode",
      "DROP TABLE IF EXISTS #{p}phoenix_kit_console_notice_events",
      "DROP TABLE IF EXISTS #{p}phoenix_kit_console_notices"
    ]
  end

  @doc false
  def down_v8_statements(prefix) do
    Helpers.validate_prefix!(prefix)
    p = prefix <> "."

    [
      retire_function(prefix, false),
      "ALTER TABLE #{p}phoenix_kit_console_site_links DROP COLUMN IF EXISTS payload_note_at",
      "ALTER TABLE #{p}phoenix_kit_console_site_links DROP COLUMN IF EXISTS payload_note",
      "DROP TABLE IF EXISTS #{p}phoenix_kit_console_history"
    ]
  end

  @doc false
  def down_v7_statements(prefix) do
    Helpers.validate_prefix!(prefix)

    [
      drop_owner_trigger(prefix),
      "DROP FUNCTION IF EXISTS #{prefix}.phoenix_kit_console_retire_ownerless_org()"
    ]
  end

  # The function behind the owner-deletion trigger (V7); with `history?` (V8) it also
  # deletes the retired sites' history, with `alerts?` (V10) their alerts and mutes, with
  # `notices?` (V11) their notices.
  defp retire_function(prefix, history?, alerts? \\ false, notices? \\ false) do
    p = prefix <> ".phoenix_kit_console_"

    history =
      if history?,
        do:
          "\n        DELETE FROM #{p}history\n          WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid);",
        else: ""

    history =
      if alerts?,
        do:
          history <>
            "\n        DELETE FROM #{p}alerts\n          WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid);" <>
            "\n        DELETE FROM #{p}alert_mutes\n          WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid);",
        else: history

    history =
      if notices?,
        do:
          history <>
            "\n        DELETE FROM #{p}notices\n          WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid);" <>
            "\n        DELETE FROM #{p}notice_events\n          WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid);",
        else: history

    """
    CREATE OR REPLACE FUNCTION #{p}retire_ownerless_org() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM 1 FROM #{p}orgs WHERE uuid = OLD.org_uuid AND deleted_at IS NULL FOR UPDATE;
      IF NOT FOUND OR EXISTS (
        SELECT 1 FROM #{p}memberships WHERE org_uuid = OLD.org_uuid AND role = 'owner'
      ) THEN
        RETURN NULL;
      END IF;

      UPDATE #{p}orgs SET deleted_at = now(), updated_at = now() WHERE uuid = OLD.org_uuid;
      DELETE FROM #{p}invites WHERE org_uuid = OLD.org_uuid;
      DELETE FROM #{p}link_requests WHERE org_uuid = OLD.org_uuid;

      UPDATE #{p}site_links SET status = 'revoked', revoked_at = now(),
        live_seen_at = NULL, updated_at = now()
        WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid)
          AND status <> 'revoked';
      UPDATE #{p}sites SET status = 'unlinked', unlinked_at = now(), updated_at = now(),
        attention = NULL, ops_attention = NULL, live_wanted_until = NULL
        WHERE org_uuid = OLD.org_uuid AND status <> 'unlinked';
      DELETE FROM #{p}snapshots
        WHERE site_uuid IN (SELECT uuid FROM #{p}sites WHERE org_uuid = OLD.org_uuid);#{history}
      RETURN NULL;
    END;
    $$
    """
  end

  defp drop_owner_trigger(prefix),
    do:
      "DROP TRIGGER IF EXISTS phoenix_kit_console_owner_deleted ON #{prefix}.phoenix_kit_console_memberships"

  defp up_v1(prefix) do
    Helpers.ensure_uuid_v7_function(prefix)
    Enum.each(up_v1_statements(prefix), &execute/1)
  end

  defp down_v1(prefix) do
    p = prefix <> "."

    for table <-
          ~w(keys org_services nonces link_requests site_links sites memberships orgs) do
      execute("DROP TABLE IF EXISTS #{p}phoenix_kit_console_#{table}")
    end
  end

  # ── internals ─────────────────────────────────────────────────────────────

  defp change(range, direction, opts) do
    Enum.each(range, &apply_step(direction, &1, opts.prefix))

    case direction do
      :up -> record_version(opts, Enum.max(range))
      :down -> record_version(opts, max(Enum.min(range) - 1, 0))
    end
  end

  defp apply_step(:up, 1, prefix), do: up_v1(prefix)
  defp apply_step(:down, 1, prefix), do: down_v1(prefix)
  defp apply_step(:up, 2, prefix), do: Enum.each(up_v2_statements(prefix), &execute/1)
  defp apply_step(:down, 2, prefix), do: Enum.each(down_v2_statements(prefix), &execute/1)
  defp apply_step(:up, 3, prefix), do: Enum.each(up_v3_statements(prefix), &execute/1)
  defp apply_step(:down, 3, prefix), do: Enum.each(down_v3_statements(prefix), &execute/1)
  defp apply_step(:up, 4, prefix), do: Enum.each(up_v4_statements(prefix), &execute/1)
  defp apply_step(:down, 4, prefix), do: Enum.each(down_v4_statements(prefix), &execute/1)
  defp apply_step(:up, 5, prefix), do: Enum.each(up_v5_statements(prefix), &execute/1)
  defp apply_step(:down, 5, prefix), do: Enum.each(down_v5_statements(prefix), &execute/1)
  defp apply_step(:up, 6, prefix), do: Enum.each(up_v6_statements(prefix), &execute/1)
  defp apply_step(:down, 6, prefix), do: Enum.each(down_v6_statements(prefix), &execute/1)

  defp apply_step(:up, 7, prefix), do: Enum.each(up_v7_statements(prefix), &execute/1)
  defp apply_step(:down, 7, prefix), do: Enum.each(down_v7_statements(prefix), &execute/1)
  defp apply_step(:up, 8, prefix), do: Enum.each(up_v8_statements(prefix), &execute/1)
  defp apply_step(:down, 8, prefix), do: Enum.each(down_v8_statements(prefix), &execute/1)
  defp apply_step(:up, 9, prefix), do: Enum.each(up_v9_statements(prefix), &execute/1)
  defp apply_step(:down, 9, prefix), do: Enum.each(down_v9_statements(prefix), &execute/1)
  defp apply_step(:up, 10, prefix), do: Enum.each(up_v10_statements(prefix), &execute/1)
  defp apply_step(:down, 10, prefix), do: Enum.each(down_v10_statements(prefix), &execute/1)
  defp apply_step(:up, 11, prefix), do: Enum.each(up_v11_statements(prefix), &execute/1)
  defp apply_step(:down, 11, prefix), do: Enum.each(down_v11_statements(prefix), &execute/1)

  defp apply_step(direction, version, _prefix) do
    raise ArgumentError,
          "no #{direction} step defined for phoenix_kit_console schema version #{version}"
  end

  defp record_version(_opts, 0), do: :ok

  defp record_version(%{prefix: prefix}, version) do
    execute("COMMENT ON TABLE #{Helpers.qualify_table(@version_table, prefix)} IS '#{version}'")
  end

  defp with_defaults(opts, version) do
    opts = Enum.into(opts, %{prefix: @default_prefix, version: version})
    Helpers.validate_prefix!(opts.prefix)
    Map.put(opts, :escaped_prefix, String.replace(opts.prefix, "'", "''"))
  end

  defp read_version(repo, escaped_prefix) do
    table_exists_query = """
    SELECT EXISTS (
      SELECT FROM information_schema.tables
      WHERE table_name = '#{@version_table}'
      AND table_schema = '#{escaped_prefix}'
    )
    """

    case repo.query(table_exists_query, [], log: false) do
      {:ok, %{rows: [[true]]}} -> read_comment_version(repo, escaped_prefix)
      _ -> 0
    end
  end

  defp read_comment_version(repo, escaped_prefix) do
    version_query = """
    SELECT pg_catalog.obj_description(pg_class.oid, 'pg_class')
    FROM pg_class
    LEFT JOIN pg_namespace ON pg_namespace.oid = pg_class.relnamespace
    WHERE pg_class.relname = '#{@version_table}'
    AND pg_namespace.nspname = '#{escaped_prefix}'
    """

    case repo.query(version_query, [], log: false) do
      {:ok, %{rows: [[version]]}} when is_binary(version) ->
        case Integer.parse(version) do
          {v, ""} -> v
          _ -> 1
        end

      _ ->
        1
    end
  end
end
