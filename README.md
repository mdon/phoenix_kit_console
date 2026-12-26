# PhoenixKit Console

Link your PhoenixKit sites to one place and watch them together. This package is the
**console**: install it on the site people sign in to (phoenixkit.eu, or your own). The
**site** side ships in core: on any PhoenixKit site, Settings → Console → Connect.

Monitoring only for now: a console sees what each site chooses to share and can't change
anything on a site.

## What a person sees

All pages are in the admin area, behind the `console` permission:

- **Console** (`/admin/console`): a card per site with its state (online, needs attention,
  not checking in, copy detected, back from a restore), a red "N alerts" badge while it
  has stopped checking in (not for a site whose alert you muted), an "N open notices"
  badge, and an "Add site" card. Above the cards, the **open notices** of every site, the
  critical ones first. Each site is also a subtab in the sidebar. Someone in several organisations sees
  the cards under each organisation's name, with a link to its Team page (a team
  organisation shows even before its first site). Unlinked sites (revoked, or forgotten
  by the site) are listed under their organisation, collapsed and read-only.
- **New organisation** (`/admin/console/orgs/new`): starts a team organisation (at most
  10 an hour per person), so a team can be set up before any site joins it. Its Team page
  is `/admin/console/orgs/:id/team`.
- **A site** (`/admin/console/sites/:id`):
  - **Overview:** a status line (Live, or the last check-in), the site's details (name,
    logo, address, time zone, sign-up), and what it shares from core (versions,
    migrations, failed jobs, job queues, users).
  - **A tab per module that shares something**, e.g. **Web Analytics**: the module's own
    report, asked from the site for the period you pick. When this console doesn't have
    that module installed, a plain view with a note to install it.
  - **Custom**, only when the site's own application shares items (`config :phoenix_kit,
    console_items: MyApp.ConsoleItems` on the site, keys `app.*`): its cards, what needs
    attention first.
  - **Notices**, once the site sent one or says it can: what the site reported itself
    (below), with each person's mute and channels and the owners' controls.
  - Above every tab, a strip with what needs attention now: the site stopped checking in,
    and its open critical and warning notices. When the site stopped checking in, a
    banner too, and its cards dimmed with when each was collected.
  - **Team:** the organisation's people and invitations.
  - **Settings:** details, key fingerprints, accepting a restored install, revoking, and
    the **Alerts** panel ("stopped checking in": mute, test alert, the owners' switch).
- **Linking** (`/admin/console/link`): the approval page a site's admin is sent to.

### Teams

Sites belong to an organisation; everyone gets a personal one. Three levels:

| Level | Can |
|---|---|
| **Owner** | everything: the team, and linking and revoking sites |
| **Operator** | sees everything and can approve new sites into the organisation |
| **Viewer** | sees everything, changes nothing |

People are invited by email. The invitation waits under **Pending invitations** at the top
of the console (and on the link page) for the account with that confirmed address, with
the organisation, who invited them and the level; it joins only when they press
**Accept**. **Decline** deletes it, and nobody is told (a notice would tell the inviter the
account exists). Opening the console, a site's address or a Team page joins nothing. Admins of the console's own site (Owner, or the Users permission)
pick people from a search; everyone else types an email and is never told whether it has
an account. An organisation holds at most 50 open invitations, a person sends at most 20
an hour, and the invited account gets at most 5 invitation notices a day across all
organisations (and one a day per organisation); `open_invites_per_org`,
`invites_per_hour` and `invite_notices_per_day` change those numbers. Team notices are written in the
recipient's language. Every check goes through `PhoenixKitConsole.Authz.can?/4`.

On a public console, give the role new accounts get the `console` permission.

Anyone but a team organisation's last owner can leave it from its Team page (its owners
are told). An owner can rename a team organisation there, and can delete one once it has no linked site left (revoke them first) and no link was
approved into it in the last hour. A personal organisation can't be deleted, and its owner
can't leave it; someone invited into another person's can. Deleting one tells the people
who were in its team.

Before deleting a team owner's account, make sure another owner can take over.
When account deletion removes the last owner, the console retires the organisation,
revokes its site links, clears its snapshots and cancels outstanding invitations
and approvals. A team with another owner keeps its sites.

## The protocol

At the root of the console's site, whatever its PhoenixKit URL prefix (`console` is a
reserved prefix):

| | |
|---|---|
| `GET /console/link?…` | where a site sends its admin; forwards to the approval page |
| `POST /console/api/v1/link/exchange` | the site trades the approved code for its link |
| `POST /console/api/v1/check-in` | the heartbeat plus the items the site shares |
| `POST /console/api/v1/unlink` | the site forgot its link (with its chain tokens, see below) |
| `GET /console/api/v1/live` | the WebSocket a site opens while someone watches it |

Every request but `GET /console/api/v1/hello` (unsigned: "a console answers here", the
protocols and the limits, asked by a site before it sends its admin to link) is signed
with the site's Ed25519 key (`PhoenixKit.ConsoleAgent.Envelope`) and sent as `application/octet-stream`, so the host's `Plug.Parsers` passes the body
through and the signature covers exactly the bytes received. The chain token in each
check-in lets the console tell a copied database (staging made from production) or a
restore from backup from the real site; only hashes of tokens are stored.

**Unlink notices.** A core that advertises the `unlink_token` capability sends its chain
tokens with an unlink notice (`"presented"`, `"next"`, as in a check-in), and the notice
counts only when they continue the chain; otherwise the site stays linked and its owners
are told the notice came from another copy of its database (once a day per site). Once a
site has advertised the capability, a notice without tokens is refused for good; from an
older core it is accepted as before (never while the link is forked or quarantined). An
accepted notice unlinks the site but **keeps what it shared**: a fresh copy of the
database holds the current token too, so the console can't tell it from the real site.
The owners are told, and an owner deletes the data with **Delete what this site shared**
on the unlinked site's page. Revoking a site from the console deletes it at once, as
before.

A site can declare up to 200 shared items in its manifest. A larger manifest is
refused on its own (`"refused": {"manifest": "too_large"}` in a 200 reply): the
heartbeat still counts, the values wait, and the console keeps the previous
manifest and snapshots until a manifest within the limit arrives.

An acknowledged check-in also carries the console's `limits` (as `hello` does), and
`deferred`: the keys of values it did not store this time (over a limit, not declared in
the manifest, or the payload could not be stored), with `deferred_truncated` when the list
itself was cut. The heartbeat counts either way. A site's core must read `deferred` to
send those values again before their next interval; core 3.13.0 does not, so there they
wait for it. Requests over a rate limit are answered `429` (`"reason": "rate_limited"`):
a link checks in at most 6 times a minute, a link code is exchanged at most 10 times a
minute, and an address is stopped after 600 requests a minute or 60 that fail (a bad
signature, an unknown link, a replay). The last one counts per address, so sites sharing
an address with a sender of bad requests wait with it; raise
`failed_requests_per_minute` where many sites come from one address.

**History.** The console keeps what a site's numbers (`stat` items) were over time, for
the sparklines and charts on the site's page, for at most 50 numbers per site. **By
default every change is kept at full precision**: a number is stored only when it
changes (and once a day while it doesn't), each change its own point at the check-in's
second. So a number that changes at every check-in grows by one row per check-in in which
it changed (the site's Settings tab shows how many points it has). Charts and sparklines
fold the points to their own resolution in the database query, so a long period never
loads every row. To save space, three switches on **Admin → Settings → Console**, each
off by default and each doing only its own thing: **group** changes into 5-minute points
(`history_bucket_seconds`, 300), **make old history coarser** (points older than 7 days
become hourly ones, hourly ones older than 90 days daily ones, keeping the last value,
minimum, maximum, sum and count), and **delete daily points** older than 730 days. The
ages can be tuned there or in `config`. Never for an item
marked as personal data, and an item that becomes one loses its history. History is plain
numbers: `encrypt_snapshots` does not cover it. It goes when an owner revokes the site, or
deletes what an unlinked site shared.

**Notices.** A site's own code tells the console that something happened, in its own
words: `PhoenixKit.ConsoleAgent.notify("shelly.signed_out", level: :critical, title:
"Shelly signed out all accounts", message: …)` and later `resolve/2` (core's guide
`console-custom-items.md`). They travel inside signed check-ins (the site brings the next
one forward), so a copy of a site's database can't send any; this console says it takes
them with `capabilities.notices` and answers which it took (`notices_ack`) and which it
refuses for good (`notices_refused`). Each key is an incident: opened, updated (the first
text is kept, the level may rise), resolved by the site or dismissed by an owner or
operator; every notice is kept as an event. Owners and operators are told when an incident
opens, rises or is resolved, through core's notifications, one type per level (**Console →
Critical site notices / Site warnings / Site info notices**), so a person can have critical
ones by Telegram and the rest in the bell; viewers aren't, nor anyone who muted the site's
notices. Everything the site says is untrusted: plain text, controls and bidi marks
stripped, at most 120 characters of title and 1,000 of message, shown escaped with links
never clickable, under "From <host>" (the address the site was linked from). A
notification carries the console's own heading, the host, the title and at most 200
characters of the message with every link replaced by "[link removed]". An owner can block
a site's notices (refused, the site is told) and set the lowest level that tells anyone
(warning by default; lower ones are kept and shown). Limits: 60 notices a site an hour and
600 a day, 100 open at once and 5,000 stored (past those the site keeps them and sends
them later; nothing is deleted to make room); a site whose notices told people more than 10
times in an hour is **held** for an hour (still stored and shown, nobody told, the owners
told once, an owner can release it); a key re-opened within 15 minutes of its last notice
is told at the next sweep if still open; 100 notifications an organisation and 20 a person
an hour (counted with alerts). Notices are kept until an owner deletes them or the
organisation goes.

**Alerts.** The console raises one alert of its own: a site **stopped checking in** (after
three check-in periods, at least 10 minutes, and never in the first minutes after the
console starts), and it ends with the next check-in. Owners and operators are told through
**Console → Site alerts**; each person can mute it (apart from the site's notices), send
themselves a test alert (once in 10 minutes), and an owner can switch it off for everyone.
At most 50 notices an organisation an hour, and 20 a person (counted with notices).

**Live view.** Nothing stays open while nobody watches. When someone opens a site, the
console sends a signed wake-up to the site (`POST <site>/<prefix>/console/wake`, the path
the site reports in its check-ins), and
the site opens the WebSocket within about a second. A site the console can't reach (a dev
box, a firewall) goes live at its next check-in instead, and its admin can choose
"Always stay connected".

## Configuration

Linking requires working PhoenixKit integration encryption. Configure a stable
`config :phoenix_kit, :integrations_encryption_key` secret on every console node
or use core's `secret_key_base` fallback. Keep the same secret across deployments.
The console refuses to create its signing key in plaintext.

The following console settings are optional.

```elixir
config :phoenix_kit_console,
  # Sites with plain http:// addresses (development consoles). Otherwise only localhost.
  allow_http_sites: false,
  # Hosts the console may call even though they resolve to private addresses.
  egress_allow_hosts: [],
  # Encrypt every stored snapshot, not only personal data (needs PhoenixKit's encryption key).
  encrypt_snapshots: false,
  # Default ages (days); Admin → Settings → Console can change them. Every switch
  # (grouping, coarser history, deleting) is only there, and OFF by default.
  # An item the site stopped sending is deleted (when switched on) after:
  snapshot_retention_days: 30,
  # History, when switched on: changes are grouped into points this many seconds wide
  # (60–3600); points become hourly ones after, hourly ones daily ones after, and daily
  # ones are deleted after:
  history_bucket_seconds: 300,
  history_raw_days: 7,
  history_hourly_days: 90,
  history_daily_days: 730,
  # Numbers per site that have history.
  history_max_keys: 50,
  # Item values stored from one check-in (sites are told; never below 10).
  items_per_check_in: 200,
  # Check-ins a minute from one link; protocol requests, and failed ones, a minute from
  # one address.
  check_ins_per_minute: 6,
  requests_per_minute: 600,
  failed_requests_per_minute: 60,
  # Invitations: open ones per organisation, sent per person an hour, notices per
  # invited account a day.
  open_invites_per_org: 50,
  invites_per_hour: 20,
  invite_notices_per_day: 5,
  # Notices: taken per site an hour and a day, open and stored per site, told per site an
  # hour before it is held, the quiet before a re-opened key tells again (seconds), and
  # notifications per organisation an hour.
  notices_per_site_hour: 60,
  notices_per_site_day: 600,
  notices_open_per_site: 100,
  notices_stored_per_site: 5_000,
  notices_notified_per_site_hour: 10,
  notice_cooldown_seconds: 900,
  notice_notifications_per_org_hour: 100,
  # Alerts ("stopped checking in"): the quiet between two opening notices (seconds),
  # notices an hour per organisation, and per person (counted with notices).
  alert_cooldown_seconds: 900,
  console_alert_notices_per_org_hour: 50,
  alert_notices_per_recipient_hour: 20,
  # Extra report renderers, by name.
  renderers: %{}
```

**Deleting is opt-in.** Nothing a site shared is deleted on its own unless an admin of the
console's site (Owner, or the Settings permission) ticks it on **Admin → Settings →
Console**: one switch deletes old snapshots, one deletes daily history points older than
an age (730 days unless set); grouping and making history coarser are switches there too.
All are off by default, the page says so, and an upgrade from a version that grouped,
thinned or pruned by default changes nothing already stored until someone ticks them;
ages in `config` alone switch nothing on. Keeping
everything doesn't stop new values from being stored: the per-site limits (200 items, 50
numbers with history) count the keys the site's manifest declares, and a key it stops
declaring goes with its data. Deleting what a site shared otherwise takes an owner's
action: revoking the site, or Delete what this site shared once it unlinked itself.

## Installation

```elixir
{:phoenix_kit_console, "~> 0.1"}
```

Run `mix phoenix_kit.update` in the host, apply the generated migration with
`mix ecto.migrate` if prompted, then enable Console in Admin → Modules.

Disabling Console temporarily returns HTTP 503 on protocol routes and closes
live streams. Existing sites retry and can resume after re-enabling. To stop
a site permanently, revoke its link in the site's Settings tab.

## Development

Needs core 3.13.0 or later (the first release with the site side of the protocol), from
Hex. With PostgreSQL running:

```sh
mix deps.get
MIX_ENV=test mix test.setup
mix test
```

Set `PGDATABASE` to use an existing test database and skip the setup command. To build
against a local core checkout instead, export `PHOENIX_KIT_PATH=../phoenix_kit` first.

## License

MIT — see [LICENSE](LICENSE) for details.

## Links

- [GitHub](https://github.com/BeamLabEU/phoenix_kit_console)
- [PhoenixKit](https://github.com/BeamLabEU/phoenix_kit)
