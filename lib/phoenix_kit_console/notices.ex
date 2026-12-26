defmodule PhoenixKitConsole.Notices do
  @moduledoc """
  Notices: a site tells the console that something happened, in its own words
  (`PhoenixKit.ConsoleAgent.notify/2` on the site, "Shelly signed out all accounts"), and
  the console tells its people. Everything here comes from a site, so all of it is
  untrusted text from a third party.

  ## On the wire

  Notices travel inside signed check-ins (`"notices"`, a list of events), so they share
  the check-in's signature, nonce, chain token and fork verdict: a copy of a site's
  database is held apart and sends none. The console stores them in the payload step,
  under the link's lock, and answers which it took:

    * `"notices_ack"`: the ids it holds now. Stored, a duplicate (a resent check-in), late
      (a `seq` at or below the last one of its key), below the owners' minimum level, or
      held: the site forgets them.
    * `"notices_refused"`: `%{id => "invalid" | "blocked"}`, for good. The site drops
      them and shows why.
    * anything else (over the rate, too many open, storage full) is in neither: the site
      sends it again later.

  A console that takes notices says so in its replies (`capabilities.notices`); a site
  sends none until it has.

  ## What is kept

  Every applied notice is an event (`PhoenixKitConsole.Schemas.NoticeEvent`, unique per
  link and id). Events of a key build an incident (`PhoenixKitConsole.Schemas.Notice`): the
  first `open` opens it, later ones update it (the latest text, the first text kept, the
  level may rise), a `resolved` closes it; an owner or operator may dismiss it. At most one
  incident of a key is open per site. Nothing is deleted on a timer: notices go when an
  owner deletes them, or with the site's data.

  ## Text

  A title is one line of at most 120 characters; a message at most 1,000, line breaks
  kept. Invalid UTF-8, NUL, C0/C1 controls, bidirectional marks and zero-width characters
  are stripped; longer text is refused (`invalid`). Pages show it escaped, links as inert
  text, under "From <host>", the host of the address the site was linked from (its name
  it can change on every check-in). Notifications carry the console's own heading, the
  title and at most 200 characters of the message, on one line, with every URL- or
  domain-like token replaced by "[link removed]" (`for_notification/2`).

  ## Who is told

  An incident opening, or rising to a higher level, at or above the owners' minimum level
  (`sites.notices_min_level`, `warning` by default) is told to the owners and operators of
  the site's organisation, minus those who muted the site's notices
  (`PhoenixKitConsole.NoticeNotifyWorker`), through three notification types, one per
  level. Its resolve is told to the people told it opened. An incident that is over before
  its notice went out (opened and resolved in one check-in, or before the job ran) tells
  nobody: it is on the page, and there is nothing left to do.

  ## Limits

  Configurable with `config :phoenix_kit_console, key: n` (`Limits.config/2`):

    * `notices_per_site_hour` (60), `notices_per_site_day` (600): events taken from a site;
      past them a notice is not taken now (the site sends it again)
    * `notices_open_per_site` (100): open incidents; a new key past it waits
    * `notices_stored_per_site` (5,000): stored events; past it new notices wait until
      someone deletes closed ones (nothing is deleted for them)
    * `notices_notified_per_site_hour` (10): incidents told about in an hour (an incident
      that rises counts once; since the last hold ended, at most an hour back). Past it the
      site is **held** for an hour (`sites.notices_held_until`): its notices are still
      taken, stored and shown, marked `held`, and nobody is told; the owners and operators
      get one notice that it is held. An owner may release it sooner.
    * `notice_cooldown_seconds` (900): a key re-opened within that time of its last notice
      is `cooldown`, and its notice goes at the next sweep if it is still open.

  A resolve of an open incident is always taken, and is told to those told it opened even
  while the site is held (it is good news, and at most one per notice told). The owners'
  `notices_mode` `block` refuses everything (`blocked`). The limits are counted under a
  lock per site, so two links of one site (or the sweep) can't pass them together.

  Deleting a notice by hand deletes its events too: a check-in resent after that (its
  reply lost) brings it back as new.
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKitConsole.{Authz, Limits, NoticeNotifyWorker}
  alias PhoenixKitConsole.Schemas.{Notice, NoticeEvent, Site, SiteLink}

  @levels ~w(info warning critical)
  @rank %{"info" => 0, "warning" => 1, "critical" => 2}
  @key ~r/\A[a-z0-9][a-z0-9_.:\-]{0,79}\z/
  @id ~r/\A[A-Za-z0-9_\-]{8,64}\z/
  @max_title 120
  @max_message 1_000
  @per_check_in 50
  @snippet 200

  @doc "The levels a notice may have, lowest first."
  @spec levels() :: [String.t()]
  def levels, do: @levels

  @doc "The rank of a level (`info` 0, `warning` 1, `critical` 2; anything else -1)."
  @spec rank(term()) :: integer()
  def rank(level), do: Map.get(@rank, level, -1)

  # ── receiving ───────────────────────────────────────────────────────────

  @doc """
  The notices of one check-in of `link` (locked by the caller). Returns
  `%{ack: ids, refused: %{id => reason}}`; ids in neither are sent again.
  """
  @spec receive(SiteLink.t(), term(), DateTime.t()) :: %{ack: [String.t()], refused: map()}
  def receive(link, notices, now \\ now())

  def receive(%SiteLink{} = link, notices, now) when is_list(notices) do
    # One site at a time (two links of a site, the sweep): its limits are counted once.
    lock_site(link.site_uuid)
    site = repo().get!(Site, link.site_uuid)

    # An entry with no id we could name in the reply is skipped; one whose id is text but
    # not an id is refused, so the site drops it.
    notices
    |> Enum.filter(&(is_map(&1) and nameable?(&1["id"])))
    |> Enum.take(@per_check_in)
    |> Enum.sort_by(&if(is_integer(&1["seq"]), do: &1["seq"], else: 0))
    |> Enum.reduce({%{ack: [], refused: %{}}, nil}, fn entry, {acc, counts} ->
      counts = counts || counts(site, now)
      {verdict, counts} = take(link, site, entry, counts, now)

      acc =
        case verdict do
          :ack -> %{acc | ack: [entry["id"] | acc.ack]}
          {:refused, reason} -> %{acc | refused: Map.put(acc.refused, entry["id"], reason)}
          :later -> acc
        end

      {acc, counts}
    end)
    |> then(fn {acc, _} -> %{acc | ack: Enum.reverse(acc.ack)} end)
  end

  def receive(_link, _notices, _now), do: %{ack: [], refused: %{}}

  @doc """
  `receive/3` inside a SAVEPOINT of the caller's transaction: a failure costs the notices
  only (none acked, so the site sends them again), never the check-in's values.
  """
  @spec receive_safely(SiteLink.t(), term()) :: %{ack: [String.t()], refused: map()}
  def receive_safely(link, notices) do
    repo().query!("SAVEPOINT pkc_notices", [], log: false)

    try do
      result = receive(link, notices)
      repo().query!("RELEASE SAVEPOINT pkc_notices", [], log: false)
      result
    rescue
      e ->
        repo().query!("ROLLBACK TO SAVEPOINT pkc_notices", [], log: false)
        repo().query!("RELEASE SAVEPOINT pkc_notices", [], log: false)
        Logger.warning("[PhoenixKitConsole] storing notices failed: #{inspect(e.__struct__)}")
        %{ack: [], refused: %{}}
    end
  end

  defp id?(id), do: is_binary(id) and Regex.match?(@id, id)

  # Printable ASCII, short: safe to name back in the reply.
  defp nameable?(id), do: is_binary(id) and Regex.match?(~r/\A[\x20-\x7E]{1,64}\z/, id)

  defp lock_site(site_uuid) do
    repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [
      "phoenix_kit_console_site_notices:" <> site_uuid
    ])
  end

  defp counts(site, now) do
    hour = DateTime.add(now, -3_600)
    day = DateTime.add(now, -86_400)

    {in_hour, in_day, stored} =
      repo().one(
        from(e in NoticeEvent,
          where: e.site_uuid == ^site.uuid,
          select:
            {filter(count(e.uuid), e.received_at >= ^hour),
             filter(count(e.uuid), e.received_at >= ^day), count(e.uuid)}
        )
      )

    open =
      repo().aggregate(
        from(n in Notice, where: n.site_uuid == ^site.uuid and n.state == "open"),
        :count
      )

    %{hour: in_hour, day: in_day, stored: stored, open: open}
  end

  defp take(link, site, entry, counts, now) do
    with true <- id?(entry["id"]) || {:refused, "invalid"},
         {:ok, event} <- validate(entry),
         :ok <- allowed(site) do
      cond do
        duplicate?(link, event) -> {:ack, counts}
        late?(link, event) -> {:ack, counts}
        true -> take_new(link, site, event, counts, now)
      end
    else
      {:refused, reason} -> {{:refused, reason}, counts}
    end
  end

  defp allowed(%Site{notices_mode: "block"}), do: {:refused, "blocked"}
  defp allowed(_site), do: :ok

  defp take_new(link, site, event, counts, now) do
    open = open_incident(site.uuid, event.key)

    cond do
      # A resolve of an open incident is always taken: a site at its limits can still
      # close what it opened.
      event.state == "resolved" and open != nil ->
        apply_event(link, site, event, open, now)
        {:ack, bump(counts, event, open)}

      over?(counts, event, open) ->
        {:later, counts}

      true ->
        apply_event(link, site, event, open, now)
        {:ack, bump(counts, event, open)}
    end
  end

  defp over?(counts, event, open) do
    counts.hour >= Limits.config(:notices_per_site_hour, 60) or
      counts.day >= Limits.config(:notices_per_site_day, 600) or
      counts.stored >= Limits.config(:notices_stored_per_site, 5_000) or
      (event.state == "open" and open == nil and
         counts.open >= Limits.config(:notices_open_per_site, 100))
  end

  defp bump(counts, event, open) do
    opened = if event.state == "open" and open == nil, do: 1, else: 0
    closed = if event.state == "resolved" and open != nil, do: 1, else: 0

    %{
      counts
      | hour: counts.hour + 1,
        day: counts.day + 1,
        stored: counts.stored + 1,
        open: counts.open + opened - closed
    }
  end

  defp duplicate?(link, event),
    do:
      repo().exists?(
        from(e in NoticeEvent, where: e.link_uuid == ^link.uuid and e.event_id == ^event.id)
      )

  # A seq at or below the last applied one of its key on this link: older news than what
  # the console holds (a resend that crossed a newer one). Taken, not applied.
  defp late?(link, event) do
    last =
      repo().one(
        from(e in NoticeEvent,
          where: e.link_uuid == ^link.uuid and e.event_key == ^event.key,
          select: max(e.seq)
        )
      )

    is_integer(last) and event.seq <= last
  end

  @doc false
  # A notice as the site sent it, checked and cleaned: `{:ok, event}` or
  # `{:refused, "invalid"}`.
  def validate(entry) do
    with key when is_binary(key) <- entry["key"],
         true <- Regex.match?(@key, key) and not String.starts_with?(key, "console."),
         seq when is_integer(seq) and seq > 0 and seq < 9_007_199_254_740_992 <- entry["seq"],
         state when state in ["open", "resolved"] <- entry["state"],
         level when level in @levels <- Map.get(entry, "level") |> default("warning"),
         {:ok, title} <- text(entry["title"], @max_title, :title),
         {:ok, message} <- text(entry["message"], @max_message, :message),
         true <- state == "resolved" or title != nil do
      {:ok,
       %{
         id: entry["id"],
         seq: seq,
         key: key,
         state: state,
         level: level,
         title: title,
         message: message,
         reported_at: reported_at(entry["at"])
       }}
    else
      _ -> {:refused, "invalid"}
    end
  end

  defp default(nil, value), do: value
  defp default(given, _value), do: given

  # The site's own time, as it said it: kept only as a well-formed timestamp, written back
  # in one form (never the site's bytes).
  defp reported_at(at) when is_binary(at) and byte_size(at) <= 40 do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _offset} -> dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp reported_at(_), do: nil

  @controls ~r/[\x{0000}-\x{0008}\x{000B}\x{000C}\x{000E}-\x{001F}\x{007F}-\x{009F}\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}-\x{2064}\x{2066}-\x{2069}\x{061C}\x{FEFF}\x{00AD}\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180B}-\x{180F}\x{3164}\x{FFA0}\x{E0000}-\x{E007F}]/u

  @doc false
  # `{:ok, cleaned | nil}` or `:error` (not text, or longer than `max` characters once
  # cleaned). Nothing is cut: a site that sends more than it may is refused.
  def text(nil, _max, _field), do: {:ok, nil}

  def text(value, max, field) when is_binary(value) and byte_size(value) <= max * 4 + 64 do
    if String.valid?(value) do
      cleaned = clean(value, field)

      cond do
        cleaned == "" -> {:ok, nil}
        # Code points, as varchar counts them (one grapheme may hold many).
        length(String.codepoints(cleaned)) > max -> :error
        true -> {:ok, cleaned}
      end
    else
      :error
    end
  end

  def text(_value, _max, _field), do: :error

  defp clean(value, field) do
    value =
      value
      |> String.replace(~r/\r\n?|[\x{2028}\x{2029}\x{0085}]/u, "\n")
      |> String.replace(@controls, "")

    case field do
      :title ->
        value |> String.replace(~r/\s+/u, " ") |> String.trim()

      :message ->
        value
        |> String.replace(~r/[\t ]+/u, " ")
        |> String.replace(~r/ *\n */u, "\n")
        |> String.replace(~r/\n{3,}/u, "\n\n")
        |> String.trim()
    end
  end

  # ── applying ────────────────────────────────────────────────────────────

  defp open_incident(site_uuid, key),
    do:
      repo().one(
        from(n in Notice,
          where: n.site_uuid == ^site_uuid and n.event_key == ^key and n.state == "open",
          lock: "FOR UPDATE"
        )
      )

  defp apply_event(link, site, %{state: "open"} = event, nil, now) do
    notice =
      repo().insert!(%Notice{
        site_uuid: site.uuid,
        link_uuid: link.uuid,
        event_key: event.key,
        level: event.level,
        title: event.title,
        message: event.message,
        first_title: event.title,
        first_message: event.message,
        state: "open",
        occurrences: 1,
        first_at: now,
        last_at: now
      })

    insert_event(link, site, event, notice, now)
    decide(notice, site, :opened, now)
  end

  defp apply_event(link, site, %{state: "open"} = event, %Notice{} = open, now) do
    notice =
      open
      |> Ecto.Changeset.change(
        level: event.level,
        title: event.title,
        message: event.message,
        occurrences: open.occurrences + 1,
        last_at: now
      )
      |> repo().update!()

    insert_event(link, site, event, notice, now)

    cond do
      # Waiting out its cooldown: the sweep tells it, unless it got worse meanwhile.
      open.delivery == "cooldown" and rank(event.level) <= rank(open.level) ->
        :ok

      # Told again only when it rose above what people were told (or reached the minimum).
      rank(event.level) > rank(open.notified_level) ->
        decide(%{notice | notify_after: nil}, site, :escalated, now)

      true ->
        :ok
    end
  end

  defp apply_event(link, site, %{state: "resolved"} = event, %Notice{} = open, now) do
    notice =
      open
      |> Ecto.Changeset.change(
        state: "resolved",
        resolution_message: event.message,
        resolved_at: now,
        last_at: now,
        notify_after: nil
      )
      |> repo().update!()

    insert_event(link, site, event, notice, now)

    # Told at the level people were told of it, which the job checks.
    if notice.notified_level, do: enqueue(notice, "resolved", notice.notified_level)
  end

  # A resolve of nothing open: kept as said, changes nothing.
  defp apply_event(link, site, %{state: "resolved"} = event, nil, now),
    do: insert_event(link, site, event, nil, now)

  defp insert_event(link, site, event, notice, now) do
    repo().insert!(%NoticeEvent{
      site_uuid: site.uuid,
      notice_uuid: notice && notice.uuid,
      link_uuid: link.uuid,
      event_id: event.id,
      seq: event.seq,
      event_key: event.key,
      state: event.state,
      level: event.level,
      title: event.title,
      message: event.message,
      reported_at: event.reported_at,
      received_at: now
    })
  end

  # Whether people are told now, and why not.
  defp decide(notice, site, transition, now) do
    # Its hold as it is now (an earlier notice of this check-in may have started one).
    site = repo().get!(Site, site.uuid)

    cond do
      rank(notice.level) < rank(site.notices_min_level) ->
        set_delivery(notice, "below_level")

      # A rise while held tells nobody; what people were told already stays as it was.
      held?(site, now) ->
        held(notice)

      flooding?(site, now) ->
        hold(site, now)
        held(notice)

      transition == :opened and cooling?(notice, now) != nil ->
        notice
        |> Ecto.Changeset.change(delivery: "cooldown", notify_after: cooling?(notice, now))
        |> repo().update!()

      true ->
        notify(notice, transition, now)
    end
  end

  defp held(%Notice{notified_level: nil} = notice), do: set_delivery(notice, "held")
  defp held(notice), do: notice

  defp set_delivery(notice, delivery),
    do: notice |> Ecto.Changeset.change(delivery: delivery) |> repo().update!()

  # "escalated" only when people were told of it already at a lower level; otherwise it
  # is news to them ("opened"), however it got here.
  defp notify(notice, _transition, now) do
    transition = if notice.notified_level, do: "escalated", else: "opened"

    notice =
      notice
      |> Ecto.Changeset.change(
        delivery: "sent",
        notified_level: notice.level,
        notified_at: now,
        notify_after: nil
      )
      |> repo().update!()

    enqueue(notice, transition)
  end

  @doc "Whether `site` is held (over its limits) at `now`."
  @spec held?(Site.t(), DateTime.t()) :: boolean()
  def held?(%Site{notices_held_until: nil}, _now), do: false
  def held?(%Site{notices_held_until: until}, now), do: DateTime.compare(until, now) == :gt

  # Counted since the last hold ended (or was released), at most an hour back: what was
  # told before a hold doesn't start the next one.
  defp flooding?(site, now) do
    since = DateTime.add(now, -3_600)

    since =
      case site.notices_held_until do
        %DateTime{} = ended -> if DateTime.compare(ended, since) == :gt, do: ended, else: since
        nil -> since
      end

    repo().aggregate(
      from(n in Notice,
        where: n.site_uuid == ^site.uuid and n.notified_at > ^since
      ),
      :count
    ) >= Limits.config(:notices_notified_per_site_hour, 10)
  end

  # Once per hold: a second notice of the same check-in finds the site held already.
  defp hold(site, now) do
    until = DateTime.add(now, 3_600)

    {n, _} =
      repo().update_all(
        from(s in Site,
          where: s.uuid == ^site.uuid,
          where: is_nil(s.notices_held_until) or s.notices_held_until <= ^now
        ),
        set: [notices_held_until: until, updated_at: now]
      )

    if n == 1 do
      %{"site_uuid" => site.uuid, "transition" => "held", "until" => DateTime.to_unix(until)}
      |> NoticeNotifyWorker.new()
      |> Oban.insert!()
    end
  end

  # The time a re-opened key's notice may go, when its last one is recent.
  defp cooling?(notice, now) do
    cooldown = Limits.config(:notice_cooldown_seconds, 900)
    since = DateTime.add(now, -cooldown)

    last =
      repo().one(
        from(n in Notice,
          where: n.site_uuid == ^notice.site_uuid and n.event_key == ^notice.event_key,
          where: n.uuid != ^notice.uuid and n.notified_at >= ^since,
          select: max(n.notified_at)
        )
      )

    last && DateTime.add(last, cooldown)
  end

  # A plain insert: a unique job takes a nested transaction, whose failure would mark the
  # check-in's whole transaction for rollback past the savepoint. The worker is idempotent.
  defp enqueue(notice, transition, level \\ nil) do
    %{
      "notice_uuid" => notice.uuid,
      "transition" => transition,
      "level" => level || notice.level
    }
    |> NoticeNotifyWorker.new()
    |> Oban.insert!()
  end

  @doc """
  The sweep (`PhoenixKitConsole.PruneWorker`): a held-back notice whose cooldown is over
  goes now, while its incident is still open.
  """
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now \\ now()) do
    due =
      repo().all(
        from(n in Notice,
          where: n.state == "open" and n.delivery == "cooldown",
          where: not is_nil(n.notify_after) and n.notify_after <= ^now,
          select: {n.uuid, n.site_uuid}
        )
      )

    Enum.each(due, &sweep_one(&1, now))
    :ok
  rescue
    e ->
      Logger.warning("[PhoenixKitConsole] the notices sweep failed: #{inspect(e.__struct__)}")
      :ok
  end

  # One notice's failure doesn't skip the others.
  defp sweep_one({uuid, site_uuid}, now) do
    repo().transaction(fn ->
      lock_site(site_uuid)

      # Blocked or unlinked meanwhile: it stays untold.
      with %Notice{state: "open", delivery: "cooldown"} = notice <-
             repo().one(from(n in Notice, where: n.uuid == ^uuid, lock: "FOR UPDATE")),
           %Site{notices_mode: "allow", status: status} = site when status != "unlinked" <-
             repo().get(Site, notice.site_uuid),
           do: sweep_due(notice, site, now)
    end)
  rescue
    e ->
      Logger.warning(
        "[PhoenixKitConsole] the notices sweep of a notice failed: #{inspect(e.__struct__)}"
      )

      :ok
  end

  # Held now: it waits for the hold to end, and goes then if still open.
  defp sweep_due(notice, site, now) do
    if held?(site, now) do
      notice
      |> Ecto.Changeset.change(notify_after: site.notices_held_until)
      |> repo().update!()
    else
      notice = notice |> Ecto.Changeset.change(notify_after: nil) |> repo().update!()
      decide(%{notice | delivery: "pending"}, site, :opened_late, now)
    end
  end

  # ── reading ─────────────────────────────────────────────────────────────

  @doc """
  The notices of a site: open first (critical, then warning, then info, newest first),
  then the closed ones newest first, at most `limit` (200).
  """
  @spec list(String.t(), keyword()) :: [Notice.t()]
  def list(site_uuid, opts \\ []) do
    limit = Keyword.get(opts, :limit, 200)

    open =
      from(n in Notice, where: n.site_uuid == ^site_uuid and n.state == "open")
      |> repo().all()
      |> sort_open()

    closed =
      repo().all(
        from(n in Notice,
          where: n.site_uuid == ^site_uuid and n.state != "open",
          order_by: [desc: n.last_at, desc: n.uuid],
          limit: ^limit
        )
      )

    Enum.take(open ++ closed, limit)
  end

  defp sort_open(notices),
    do: Enum.sort_by(notices, &{-rank(&1.level), -DateTime.to_unix(&1.last_at)})

  @doc "The open critical and warning notices of `site_uuids`, for the strips, at most 20."
  @spec open_attention([String.t()]) :: [Notice.t()]
  def open_attention([]), do: []

  def open_attention(site_uuids) do
    repo().all(
      from(n in Notice,
        where: n.site_uuid in ^site_uuids and n.state == "open",
        where: n.level in ["warning", "critical"],
        order_by: [
          desc: fragment("CASE ? WHEN 'critical' THEN 2 ELSE 1 END", n.level),
          desc: n.last_at,
          desc: n.uuid
        ],
        limit: 20
      )
    )
  end

  @doc "Open notices per site, for `site_uuids` (`%{site_uuid => {count, highest level}}`)."
  @spec open_counts([String.t()]) :: %{String.t() => {pos_integer(), String.t()}}
  def open_counts([]), do: %{}

  def open_counts(site_uuids) do
    from(n in Notice,
      where: n.site_uuid in ^site_uuids and n.state == "open",
      group_by: n.site_uuid,
      select:
        {n.site_uuid, count(n.uuid),
         max(
           fragment(
             "CASE ? WHEN 'critical' THEN 2 WHEN 'warning' THEN 1 ELSE 0 END",
             n.level
           )
         )}
    )
    |> repo().all()
    |> Map.new(fn {site, count, top} -> {site, {count, Enum.at(@levels, top)}} end)
  end

  @doc "The events of an incident, oldest first."
  @spec events(Notice.t()) :: [NoticeEvent.t()]
  def events(%Notice{uuid: uuid}),
    do:
      repo().all(
        from(e in NoticeEvent,
          where: e.notice_uuid == ^uuid,
          order_by: [e.received_at, e.seq]
        )
      )

  @doc "Whether a site has sent notices, or said it can."
  @spec any?(Site.t(), SiteLink.t() | nil) :: boolean()
  def any?(%Site{uuid: uuid}, link) do
    capable?(link) or repo().exists?(from(n in Notice, where: n.site_uuid == ^uuid))
  end

  @doc "The sites of `site_uuids` that hold notices, in one query (the sidebar)."
  @spec sites_with_notices([String.t()]) :: %{String.t() => true}
  def sites_with_notices([]), do: %{}

  def sites_with_notices(site_uuids) do
    from(n in Notice, where: n.site_uuid in ^site_uuids, distinct: true, select: n.site_uuid)
    |> repo().all()
    |> Map.new(&{&1, true})
  end

  @doc "Whether a site's console link said it takes notices."
  @spec capable?(SiteLink.t() | nil) :: boolean()
  def capable?(%SiteLink{capabilities: %{"notices" => n}}) when is_integer(n) and n >= 1,
    do: true

  def capable?(_link), do: false

  @doc "Whether new notices of the site wait because it holds as many as it may store."
  @spec storage_full?(Site.t()) :: boolean()
  def storage_full?(%Site{uuid: uuid}) do
    repo().aggregate(from(e in NoticeEvent, where: e.site_uuid == ^uuid), :count) >=
      Limits.config(:notices_stored_per_site, 5_000)
  end

  # ── what people do ─────────────────────────────────────────────────────

  @doc "Dismisses an open notice (owners and operators). A later notice of its key opens a new one."
  @spec dismiss(Site.t(), String.t(), map()) :: :ok | {:error, :forbidden | :not_found}
  def dismiss(%Site{} = site, notice_uuid, actor) do
    if Authz.can?(actor, :receive_alerts, site) do
      {count, _} =
        repo().update_all(
          from(n in Notice,
            where: n.uuid == ^notice_uuid and n.site_uuid == ^site.uuid and n.state == "open"
          ),
          set: [
            state: "dismissed",
            dismissed_at: now(),
            dismissed_by_uuid: actor.uuid,
            notify_after: nil,
            updated_at: now()
          ]
        )

      if count == 1, do: :ok, else: {:error, :not_found}
    else
      {:error, :forbidden}
    end
  end

  @doc "Deletes one notice with its events (owners only)."
  @spec delete(Site.t(), String.t(), map()) :: :ok | {:error, :forbidden}
  def delete(%Site{} = site, notice_uuid, actor) do
    if Authz.can?(actor, :manage_alerts, site) do
      repo().delete_all(
        from(n in Notice, where: n.uuid == ^notice_uuid and n.site_uuid == ^site.uuid)
      )

      :ok
    else
      {:error, :forbidden}
    end
  end

  @doc "Deletes every closed notice of a site, with its events (owners only). `{:ok, count}`."
  @spec delete_closed(Site.t(), map()) :: {:ok, non_neg_integer()} | {:error, :forbidden}
  def delete_closed(%Site{} = site, actor) do
    if Authz.can?(actor, :manage_alerts, site) do
      {:ok, n} =
        repo().transaction(fn ->
          {n, _} =
            repo().delete_all(
              from(n in Notice, where: n.site_uuid == ^site.uuid and n.state != "open")
            )

          # Resolves of nothing open belong to no incident.
          repo().delete_all(
            from(e in NoticeEvent, where: e.site_uuid == ^site.uuid and is_nil(e.notice_uuid))
          )

          n
        end)

      {:ok, n}
    else
      {:error, :forbidden}
    end
  end

  @doc "Deletes every notice of a site (its data went: an owner's revoke, a purge)."
  @spec delete_for_site(String.t()) :: :ok
  def delete_for_site(site_uuid) do
    repo().delete_all(from(e in NoticeEvent, where: e.site_uuid == ^site_uuid))
    repo().delete_all(from(n in Notice, where: n.site_uuid == ^site_uuid))
    :ok
  end

  @doc """
  The owners' controls for a site: `notices_mode` (`"allow"` | `"block"`),
  `notices_min_level` (a level), or `release: true` to end a hold now. Owners only.
  """
  @spec configure(Site.t(), map(), keyword()) :: :ok | {:error, :forbidden | :invalid}
  def configure(%Site{} = site, actor, changes) do
    set =
      Enum.flat_map(changes, fn
        {:mode, mode} when mode in ["allow", "block"] -> [notices_mode: mode]
        {:min_level, level} when level in @levels -> [notices_min_level: level]
        # Ended now, not cleared: what was told before it doesn't hold the site again.
        {:release, true} -> [notices_held_until: now()]
        _ -> [:invalid]
      end)

    cond do
      :invalid in set or set == [] ->
        {:error, :invalid}

      not Authz.can?(actor, :manage_alerts, site) ->
        {:error, :forbidden}

      true ->
        repo().update_all(from(s in Site, where: s.uuid == ^site.uuid),
          set: Keyword.put(set, :updated_at, now())
        )

        :ok
    end
  end

  # ── text for notifications ─────────────────────────────────────────────

  @url ~r<\S*://\S*|\bwww\.\S*|\bmailto:\S*|\S+@\S+\.\S+|\b[\w\-]+([.．。｡][\w\-]+)+/\S*|\b\d{1,3}(\.\d{1,3}){3}\b|\btel:\S*|\b[\w\-]+([.．。｡][\w\-]+)*[.．。｡]\p{L}{2,}\b>iu

  @doc """
  A site's text as a notification carries it: one line, every URL-, address- or
  domain-like token replaced by "[link removed]", at most `max` characters (an ellipsis
  when cut). nil stays nil.
  """
  @spec for_notification(String.t() | nil, pos_integer()) :: String.t() | nil
  def for_notification(text, max \\ @snippet)
  def for_notification(nil, _max), do: nil

  def for_notification(text, max) when is_binary(text) do
    cleaned =
      text
      |> String.replace(@url, gettext("[link removed]"))
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if String.length(cleaned) > max,
      do: (cleaned |> String.slice(0, max - 1) |> String.trim_trailing()) <> "…",
      else: cleaned
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
