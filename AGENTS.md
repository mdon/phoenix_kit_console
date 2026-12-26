# AGENTS.md

Guidance for AI agents working on `phoenix_kit_console`.

## Overview

The console half of PhoenixKit Console: people link their PhoenixKit sites to one
place and watch them together. This package is installed on the site people sign in
to (phoenixkit.eu, or any site that wants to be a console); the **site** half ships
in core as `PhoenixKit.ConsoleAgent`, where a site connects itself from
Settings → Console and checks in on its own clock. Monitoring only: a console sees
what each site chooses to share and can't change anything on a site.

- **Depends on:** `phoenix_kit` `>= 3.13.0 and < 4.0.0` (Hex; the floor is the first
  core release that carries `PhoenixKit.ConsoleAgent`, and mix.lock pins it), plus
  `phoenix_live_view`, `websock_adapter`, `mint` (the wake-up call) and `gettext`
  (the module's own backend). No sibling `phoenix_kit_*` deps.
- **Consumed by:** no package depends on it. Modules installed on a *site*
  (phoenix_kit_web_analytics first) expose `console_items/0` / `console_renderers/0`,
  which a console reads duck-typed — a report whose renderer isn't installed here
  shows a note, not an error.
- **Admin surface:** parent tab `/admin/console` (priority 660, `:admin_modules`
  group, behind the `console` permission) with one dynamic sidebar child per site the
  person sees; hidden subtabs for Add a site, Link a site, New organisation, an
  organisation's Team (`console/orgs/:id/team`, the same `TeamLive` as a site's), and each
  site's Overview, Team, Settings and per-module Shared pages.
- **Module key** `"console"`; settings prefix `console_` (`console_enabled`, and the
  retention switches and ages of `PhoenixKitConsole.Retention`, set on Admin → Settings →
  Console).

## What this module does NOT do

- **No commands to a site.** Monitoring only. `Authz` grants `:send_commands` to
  owner and operator so the level exists, but nothing sends a command; a change that
  reaches a site stays the site admin's, not the console's.
- **No signing or hashing of its own.** Every signature is made and verified with
  core's `PhoenixKit.ConsoleAgent.Crypto` / `Envelope`; never reimplement them here.
- **No token or code values in the database.** Chain tokens and link codes are stored
  as hashes only, so a database read leaks nothing that can be replayed.
- **No site side.** Linking, check-ins and the live socket on the *site* are core's
  `PhoenixKit.ConsoleAgent`; this package cannot link anything against a core that
  lacks it.
- **No analytics of its own.** A site's report is drawn by a renderer from a module
  installed on the console (`console_renderers/0`, or
  `config :phoenix_kit_console, renderers: %{…}`); this package stores and forwards
  answers, it doesn't interpret them.
- **No JavaScript.** `js_sources/0` is unimplemented (default `[]`); every
  interaction uses a `phx-` binding. `css_sources/0` names the app so the host's
  Tailwind scans its templates.
- **No services yet.** `PhoenixKitConsole.Service` is the shape only; no service
  exists and nothing writes `phoenix_kit_console_org_services`.
- **No notification delivery of its own.** Team notices, alert notices and site notices
  are core `PhoenixKit.Activity` entries; core's notifications deliver them (bell, inbox,
  email, …), under the notification type `console` with its sub-types `alerts`,
  `notices_critical`, `notices_warning` and `notices_info` (`notification_types/0`,
  `AlertNotifyWorker.actions/0`, `NoticeNotifyWorker.actions/1`, `visible?/2`).
- **No alert inferred from what a site shares.** Items are shown, never judged: a site
  that wants people told says so itself (`Notices`). The console's one alert of its own is
  "stopped checking in", which a dead site can't send.

## Commands

```bash
mix deps.get
mix test.setup        # create the test database (alias for ecto.create)
mix test              # needs PostgreSQL; :integration tests are excluded without it
mix precommit         # compile --warnings-as-errors + deps.unlock --check-unused
                      # + hex.audit + format --check-formatted + credo --strict + dialyzer
mix format          # mix credo --strict / mix dialyzer run standalone too
```

### Local cross-repo development

`phoenix_kit` resolves from Hex by default. To build against a local checkout:

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix test
```

The variable is the dep's app name upper-cased with `_PATH`. Unset = the published
pin, so `mix hex.publish` and CI resolve exactly as before. Never hand-edit a
`phoenix_kit*` dep into a `path:` tuple — a committed path dep ships a broken
package. `PHOENIX_KIT_FLOOR=1` resolves exactly the requirement's floor, which is how
the lock is re-pinned when the floor moves.

Strings: after adding or changing one,
`PHOENIX_KIT_PATH=../phoenix_kit mix gettext.extract --merge`, then fill the new
`msgstr` in `et` and `ru` (`en` stays empty) and clear any `#, fuzzy`.

## Conventions

- **Module key** `"console"`, used consistently across every callback; tab ids are
  `:admin_console*` for the static tabs.
- **Protocol routes live at the root** (`/console/...`, `PhoenixKitConsole.Routes`),
  not under the host's PhoenixKit URL prefix: a site builds them from the console's
  origin alone and can't know another site's prefix. `console` is a reserved prefix
  (`reserved_route_prefixes/0`).
- **One permission function**: `PhoenixKitConsole.Authz.can?/4`. Context functions
  check it themselves; pages only hide what they can't do. The role is read from the
  database on every call, never cached. A check that is followed by a change runs inside
  `Orgs.with_lock/2` (the organisation's row lock, which every team change takes), so a
  role changed meanwhile is seen. The few reads that take only an organisation id
  (`Orgs.members/1`, `invites/1`, `Sites.list_sites/1`) check nothing and say so: reach
  them only with an id that came through the person's memberships.
- **Only a structured `{"status": "revoked"}` reply stops a site.** Never answer a
  revoked or forked link with a bare 401/403 — core retries those and the site never
  stops.
- **Hashes of chain tokens and codes, never the values** (`head_hash` /
  `prev_head_hash`, the link code).
- **Signing and verification go through core's `ConsoleAgent.Crypto` / `Envelope`**,
  and a nonce is claimed only after the signature verifies, so an unsigned request
  can't burn one.
- **Gettext backend** `PhoenixKitConsole.Gettext`; the catalogue is `priv/gettext`
  (`en`, `et`, `ru`). A tab or permission label is *data* the extractor can't see:
  pin it in `PhoenixKitConsole.translatable_labels/0` (a test compares the two) or
  the sidebar shows English in every locale.
- **Schemas**: `@primary_key {:uuid, UUIDv7, autogenerate: true}` +
  `use PhoenixKit.SchemaPrefix` (guarded by
  `test/schema_prefix_conformance_test.exs`).
- **Everything a site sends is untrusted**: bounded and cleaned before it is stored
  (`Snapshots`) and again before it is drawn; the renderers print text only, and a
  logo is taken only from the site's own https host.
- **`enabled?/0` answers `false` when it can't tell** (it rescues and catches) — boot
  ordering and a stopped test sandbox both hit this.
- **LiveViews** `use PhoenixKitWeb, :live_view`; pages sit in the admin live session
  core injects, behind the `console` permission.
- **Dynamic tab ids are atoms built from positions** (`:"admin_console_s#{idx}"`),
  never from a site's id or a source name a site sends — those would mint a new atom
  for every site ever listed.

- **The heartbeat is committed before the payload.** `CheckIns` writes the chain verdict
  and last-seen in one transaction, then stores what the site shares in a second one that
  re-locks the link and checks it is still `active` at the same `head_hash`. Never fold the
  payload back into the first: a bad manifest or an oversized check-in would cost a site
  its status. Whatever the payload step doesn't store goes back to the site as `deferred`
  (and `refused` for a manifest), so the site resends it instead of believing it sent.
- **Grouping, coarsening and deleting what sites shared are opt-in.** By default history
  keeps every change at full precision (a point at the check-in's second). Grouping into
  5-minute points, compaction to hourly/daily, deleting old daily points and snapshot
  retention each run only when an admin ticks its own switch on Admin → Settings →
  Console (`Retention`, settings `console_history_grouping_enabled`,
  `console_history_compaction_enabled`, `console_history_delete_enabled`,
  `console_snapshot_prune_enabled`, all default off; charts fold in SQL;
  `config` gives ages only); a site's own unlink notice keeps its data (an owner deletes
  it, `Sites.delete_shared/2`). Never add a default that deletes.
- **Site notices are untrusted text from a third party** (`Notices`). Validated and
  cleaned on arrival (`Notices.validate/1`: plain text, controls/bidi/zero-width stripped,
  over-long refused, never cut), shown escaped with links never clickable under "From
  <host>" (the host of `sites.url`, pinned at link time, never the name a check-in
  rewrites), and in a notification only through `Notices.for_notification/2` under a
  heading the console writes. Never render a site's notice text as HTML or Markdown, never
  make a link of it, and never put it in a notification's title.
- **Notices arrive only in a check-in's payload step**, under the link lock and a
  SAVEPOINT (`Notices.receive_safely/2`), also for a `:retry` verdict: each event is stored
  once per `(link_uuid, event_id)`, so a resent check-in acks again and stores nothing
  twice. The reply's `notices_ack` (taken: stored, duplicate, late, below level, held) and
  `notices_refused` (`invalid` / `blocked`, for good) are the site's only way to forget a
  notice; anything else (a cap, a failure) is in neither and comes again. Never ack a
  notice that wasn't stored, and never refuse one for a cap.
- **Nothing deletes a notice on a timer.** They go when an owner deletes them
  (`Notices.delete/3`, `delete_closed/2`), with the site's data (`Snapshots.delete_for_site`)
  or with the organisation (the retire trigger). A cap refuses to take more, it never
  makes room.
- **The stale alert** (`Alerts`, table `alerts`, key `console.stale`) is raised by the
  sweep and ended by the payload step's `Alerts.checked_in/1`, inside `Alerts.safely/1`.
  Its notices go to owners and operators (`:receive_alerts`) who haven't muted the site's
  alerts (`alert_mutes.kind = "alerts"`), with `actor_uuid: nil`, once per person and
  notice (`AlertNotifyWorker`). Mutes are per kind: muting notices never mutes this.
- **Only declared keys are stored.** A value whose key the stored manifest doesn't list
  is deferred, and a manifest drops the snapshots and history of keys it no longer lists.
- **Rate limits** (core's `RateLimiter.Backend`): per address 600 protocol requests a
  minute (`requests_per_minute`), and 60 *failed* ones (`failed_requests_per_minute`), after which even good
  requests from it wait; per link 6 check-ins a minute (`check_ins_per_minute`, counted
  after the signature verifies); the live route 120 upgrades a minute per address and 20
  per link. The test config raises the per-link check-in limit and both per-address ones,
  because every test request comes from one address.

### Landmines

- **A site's live fence is its own counter, and a restore takes it back.** The console
  takes a lower fence once the last socket has been quiet for 30 s, and an accepted
  restore resets it to 0 (`Live.connected/2`, `CheckIns`). Making the fence strictly
  increasing again leaves a restored site refused (`4001`, which it never retries) for
  hours.
- **The floor is 3.13.0 because core 3.12.0 has no site side.** Lowering it admits a
  core the module can't link against (`ConsoleAgent.Crypto` / `Envelope` are missing);
  `test/core_pin_conformance_test.exs` fails when mix.lock is off the floor, so re-pin
  with `PHOENIX_KIT_FLOOR=1 mix deps.update --all`, never a plain update.
- **`varchar(n)` counts code points, not graphemes.** Cut a site- or user-supplied
  string with `Snapshots.clean/2` (code points, NUL removed), never a grapheme slice:
  a NUL reaches PostgreSQL and the insert raises — a 500 on an unrelated page.
- **`mix.lock` reflects the Hex pins.** A `mix deps.get` under `PHOENIX_KIT_PATH` can
  rewrite it for local core's transitive deps; don't commit that. A legitimate Hex
  bump (a transitive dep's new floor) is fine on its own.
- **The signature covers the exact bytes received.** Protocol requests are
  `application/octet-stream` and the API scope pipes through nothing (no session, no
  CSRF, no `accepts`); a host plug or parser that reads the body first breaks every
  verification at once, and the failure reads like bad keys.
- **Labels declared as data are invisible to the extractor** (tabs, permission
  metadata, `console_children/1`). No error anywhere — just an English sidebar in
  every locale; `translatable_labels/0` and its test are the only net.

## Architecture

```
lib/phoenix_kit_console.ex         the PhoenixKit.Module implementation: tabs, the
                                   dynamic sidebar (console_children/1), pinned labels
lib/phoenix_kit_console/
├── authz.ex                       the one permission function, can?/4
├── check_ins.ex                   the console's half of a check-in: envelope verdict,
│                                  chain-token table, what the site reported
├── linking.ex                     approval page logic, single-use code, exchange
├── live.ex                        viewer lease, the signed wake-up call, go_live fallback
├── live_socket.ex                 one site's WebSocket: fencing token, stream/idle
├── egress.ex                      public-address guard on every call the console starts
├── nonces.ex                      single-use nonces across nodes (one conflicting insert)
├── identity.ex                    the console's own Ed25519 key, encrypted at rest
├── snapshots.ex / items.ex        what sites share: bounded storage, filtered reads
├── history.ex                     numbers over time: on change, full precision; opt-in
│                                  grouping and hourly/daily compaction
├── limits.ex                      what one check-in may carry (told to sites in replies)
├── orgs.ex / sites.ex             organisations, memberships, invites; sites and links
├── team_notices.ex                activity entries when a team changes around someone
├── events.ex                      PubSub lifecycle events (+ Services.dispatch)
├── services.ex / service.ex       the service plug: shape only, none installed
├── renderers.ex                   who draws a site's report on this console
├── alerts.ex                      the console's own alert (stopped checking in), mutes
│                                  (per kind), test alert
├── alert_notify_worker.ex         one notice per alert transition, to each recipient
├── notices.ex                     notices a site sends: validation, incidents and
│                                  events, the owners' controls, caps and the hold
├── notice_notify_worker.ex        one notification per notice transition, per recipient
├── migrations.ex                  the versioned chain, current version 11
├── routes.ex                      the protocol routes at the root
├── prune_worker.ex                the 5-minute Oban cron (nonces, stale links, the alerts
│                                  sweep for silent sites, the notices cooldown sweep;
│                                  history compaction, daily-point deletion and snapshot
│                                  pruning only when switched on)
├── schemas/                       org, membership, invite, site, site_link,
│                                  link_request, snapshot, key, org_service, alert,
│                                  alert_mute, notice, notice_event
└── web/                           context.ex (person, org in view, role, paths),
                                   sites_live / site_live / team_live / link_live /
                                   add_site_live / new_org_live, api_controller.ex,
                                   live_socket_controller.ex, link_redirect_controller.ex,
                                   components.ex, item_cards.ex, core_overview.ex,
                                   generic_report.ex, notices_tab.ex
```

**Data model** (all `phoenix_kit_console_*`, UUIDv7 keys):

| Table | What it is |
|---|---|
| `orgs` | the owner of sites; `org_uuid` is the public id, `type` is `personal` (made for every account on first visit) or `team` |
| `memberships` | a person's role in an org, stored as a validated string (`owner` / `operator` / `viewer`) |
| `invites` | an email and a level; becomes a membership when the account with that confirmed email accepts it (`Orgs.accept_invite/2`); never joined automatically |
| `sites` | the stable thing; `status`: `pending`, `active`, `forked`, `quarantined`, `unlinked` (a tombstone kept for references), `provisioning` (later) |
| `site_links` | one revocable credential per link: the site's public key, its address, the chain-token **hashes** (`head_hash`, `prev_head_hash`), wake-up and live-socket state |
| `link_requests` | an approved linking request: the single-use code (hashed, 2 minutes) bound to key, address and callback |
| `nonces` | claimed nonces, unique on `(link_key, nonce)` |
| `snapshots` | the latest value of each item a site shares; `encoding` is `json` or `enc:v1` (encrypted; always for personal data) |
| `history` | numeric `stat` values over time per site and key: raw points (`resolution` 0: one per change at the check-in's second, or 5-minute buckets with grouping on), hourly (1) and daily (2), each with last/min/max/sum/count; written on change (and once a day while a value holds), never for personal data |
| `alerts` | the console's own alert of a site (`console.stale`): `state`, counts, `generation` per incident, when notified, a notice held back or suppressed |
| `alert_mutes` | a person who muted a site's `alerts` (stopped checking in) or its `notices` (`kind`) |
| `notices` | an incident a site reported (`event_key`; at most one open per site and key): level, latest and first text, `state` open/resolved/dismissed, `delivery` (sent, below_level, held, cooldown) |
| `notice_events` | every notice applied, unique per `(link_uuid, event_id)`, with its `seq`, state, level and text, the site's time as said and the console's |
| `keys` | the console's own signing key, one `active` row, private key encrypted |
| `org_services` | a service an org's owner enabled; nothing writes it yet |

**PubSub** (core's `PhoenixKit.PubSub.Manager`): `"phoenix_kit_console:org:<org_uuid>"`
per organisation and `"phoenix_kit_console:events"` for everything (services).
Messages are `{:phoenix_kit_console, event, %{org_uuid: …, site_uuid: …}}` with
events `:site_created`, `:site_linked`, `:site_checked_in`, `:site_live`,
`:link_forked`, `:link_quarantined`, `:link_revoked`, `:site_unlinked`,
`:members_changed`. Nothing is broadcast on a shared per-site topic.

**Settings**: `console_enabled` (module enable/disable) and the opt-in retention keys
(`PhoenixKitConsole.Retention`), through core's Settings API.

**Permissions**: the core permission `console` gates the whole admin area. Inside
it, `Authz.can?/4` grants per organisation role:

| action | owner | operator | viewer |
|---|---|---|---|
| `:view`, `:view_business` | ✓ | ✓ | ✓ |
| `:send_commands` (once commands exist), `:approve_link`, `:receive_alerts` | ✓ | ✓ | |
| `:manage_sites`, `:manage_members`, `:manage_alerts` | ✓ | | |

## Database & migrations

Module-owned and versioned: `lib/phoenix_kit_console/migrations.ex` implements
`current_version/0`, `migrated_version_runtime/1`, `up/1`, `down/1`, tracks the
installed version in a `COMMENT ON TABLE` on `phoenix_kit_console_orgs`, and is
returned from `migration_module/0`. `mix phoenix_kit.update` in the host generates
the migration that calls it, honouring the host's `--prefix`.

Current version **11**: v1 orgs, memberships, sites, links, link requests, nonces,
org services and the console's key; v2 snapshots and the manifest; v3 live view
(lease, wake-up and socket state); v4 the three team levels; v5 invites; v6 the
clean-up and approval-limit indexes. V7 retires organisations and revokes their
links when account deletion removes the last owner. Keep this on the membership
cascade so it rolls back if the account deletion fails. V8 adds `history`, the link's
`payload_note`, and makes that trigger delete history too (its function is built by
`retire_function/2`, so V7 and V8 share one text). V9 adds `orgs.created_by_uuid` (no
foreign key), which the hourly limit on new organisations counts. V10 adds `alerts`,
`alert_mutes` and `sites.alerts_enabled` (default true), makes the retire trigger delete
alerts and mutes too, and clears the active links' `manifest_hash`, so every site sends its
manifest again and its `notify` fields are read (a site that never declared one is
unaffected: core adds the key only when set). V11 adds `notices` and `notice_events`,
`notices_mode` / `notices_min_level` / `notices_held_until` on sites and a `kind` on mutes,
closes the alert rows other than `console.stale` as `retired` (item alerts are gone; the
rows are kept), and makes the
retire trigger delete notices too. Adding a version means bumping
`@current_version` and adding the step; every statement stays schema-qualified with
the prefix, index names bare, existence checks anchored to the target schema, and
each version records itself.

`test/support/test_migration.ex` is the checked-in equivalent of the generated host
migration, so the suite runs against exactly the DDL an install gets.

## Testing

`test/test_helper.exs` preflights PostgreSQL with the repo's own credentials (core's
`PhoenixKit.TestSupport.PostgresPreflight`), runs **core's** versioned migrations
and then this module's through `Test.Migration`, and only then starts the sandbox.
Without a reachable database every `:integration` test is excluded — `DataCase` and
`LiveCase` tag themselves — so a DB-less run is green but proves little; the suite
is meant to run against a real PostgreSQL.

```bash
PHOENIX_KIT_PATH=../phoenix_kit mix test     # against local core
PGDATABASE=my_db mix test                    # an existing database, no test.setup
```

`PGUSER` / `PGPASSWORD` / `PGHOST` override credentials, `PGPOOL` bounds the pool.

- `PhoenixKitConsole.DataCase` — sandbox + changeset helpers.
- `PhoenixKitConsole.LiveCase` — the test endpoint/router for LiveView and controller
  tests, with fake scopes core's role checks read.
- `PhoenixKitConsole.ProtocolHelpers` — signs requests **exactly as a site does**
  (core's `ConsoleAgent.Crypto` / `Envelope`); the suite's site half. Protocol tests
  go through it, never through hand-rolled signatures.
- `test/support/` is compiled only in `:test` (`elixirc_paths/1` in mix.exs), so
  `DataCase` and `TestRepo` don't leak into the published package.

Known noise: a migration-version warning when the test migration's number sorts
below one already run, and a plaintext-encryption warning when no integration
encryption key is set (`config/test.exs` sets a dedicated one, so the suite proves
the console's private key is stored encrypted as in production).

## Feature notes

None. There is no `dev_docs/guides/` yet; the paragraph-length narrative lives in
`README.md` (the protocol, live view, teams) and in each module's `@moduledoc`.
Rules and pointers are in this file.

## Versioning & releases

SemVer. The version is single-sourced in `mix.exs` (`@version`); `version/0`
reads it at compile time and the behaviour test asserts against
`Mix.Project.config()[:version]`, so nothing else needs bumping.

Release procedure (the steps the maintainer runs):

1. Bump `@version` in `mix.exs`; add a `CHANGELOG.md` entry headed `## x.y.z - YYYY-MM-DD`.
2. `mix precommit` clean.
3. Commit (`"Bump version to x.y.z"`) and push; verify the push landed.
4. `mix hex.publish`.
5. Tag, matching the form of the newest existing tag (`git tag --sort=-creatordate | head -1` shows it), and push the tag.
6. GitHub release via `gh release create` if the repo does those (`gh release list` shows whether it does).

Tags are immutable pointers: never tag before the commit is pushed and the
publish has succeeded.

## Pull requests & commits

- Commit messages start with an action verb (`Add`, `Update`, `Fix`, `Remove`, `Merge`).
- Version bumps and CHANGELOG entries land with the release commit on upstream, not in feature PRs.
- **Review files** (same rule as `phoenix_kit` core). Where a review goes depends on what was reviewed:

  | What was reviewed | Where the review goes |
  |---|---|
  | One pull request | `dev_docs/pull_requests/{year}/{pr_number}-{slug}/{AGENT}_REVIEW.md` |
  | A release (everything since the last release, before the next) | `dev_docs/release_reviews/{version}/{AGENT}_REVIEW.md` |
  | Anything else (direct commits, a batch of merges, a topic, a week) | `dev_docs/reviews/{YYYY-MM-DD}-{topic}/{AGENT}_REVIEW.md` |

- ⚠️ **`dev_docs/pull_requests/` holds pull requests only.** Every folder in it starts with a real PR number. A review of anything that is not one PR goes to `release_reviews/` or `reviews/`. A review of several PRs at once writes one file per PR there and its summary in `reviews/`.
- **Only `pull_requests/` has a `{year}/` level.** `release_reviews/` is by version (`1.2.0`, no `v`), `reviews/` by the day of the review and a topic (`2026-11-05-direct-commits`).
- **A release review is filed under the version it is for**, not under a date. The folder is made when the first review is written, and is used by every agent reviewing that release.
- **Each agent writes its own file** (`CLAUDE_REVIEW.md`, `CODEX_REVIEW.md`, `GEMINI_REVIEW.md`, …) and never edits another agent's. A second review of the same thing by the same agent is a new section in its own file, or a file with the date in its name (`CODEX_REVIEW_2026-11-21.md`). `FOLLOW_UP.md` beside the reviews records how each finding was resolved.
- **A review is written to its file, not only said in the chat.** A review that fixed things names the commits.
- **Severities:** `BUG - CRITICAL/HIGH/MEDIUM`, `IMPROVEMENT - HIGH/MEDIUM`, `NITPICK`.

## TODOs

- **Commands.** `Authz` grants `:send_commands` to owner and operator, but no command
  exists. Trigger: the first command — it adds the action to the pages and the
  protocol, and the grant stops being groundwork.
- **Services.** `PhoenixKitConsole.Service` is the shape only; discovery by beam scan
  comes with the first real service, and nothing writes
  `phoenix_kit_console_org_services` until one exists.
- **Key rotation.** `Identity` keeps one active key; retiring a row and adding one is
  not implemented. Trigger: the first rotation policy or compromise.
- **Columns written and never read** (`fork_detected_at`, `last_ip`,
  `site_info` beyond the name) are groundwork for the fork
  and wake-up diagnostics no page shows yet. Don't drop them as dead code, and don't
  build on them without the page that justifies them.
- **Server and runtime health.** An idea, not planned: see dev_docs/ideas/runtime-health.md (level 1 an app-runtime core item, level 2 machine memory/OOM). Trigger: someone asking for it.
