defmodule PhoenixKitConsole.Snapshots do
  @moduledoc """
  What sites share (phase 2): the manifest of a link's items and the latest snapshot of each.

  Called from a check-in the console accepted, after its heartbeat is committed, under the
  link's row lock (`store/3`):

    * `manifest` (when sent): checked, then stored on the link with its hash; the reply
      acknowledges the hash (`manifest_ack`) so the site stops sending it. A manifest that
      fails the checks (more than `Limits.manifest/0` entries, a key twice, a
      `personal_data` that isn't a boolean) is **refused**: not stored, not acknowledged, and
      no values are kept from that check-in (they can't be classified). The same holds when
      the site's `manifest_hash` differs from the stored one and no manifest came with it.
    * `items`: each value whose key the stored manifest declares is upserted as the site's
      latest snapshot (at most `Limits.items/0` a check-in); a tombstone deletes one. Every
      value not stored is returned as **deferred**, so the reply tells the site and it sends
      the value again next time rather than believing it delivered.
    * a stored manifest removes the snapshots (and history) of keys it no longer declares
    * the site's `attention` becomes the worst attention of its snapshots, `ops_attention`
      the worst of its operational ones (for a level that sees operations only)
    * a numeric `stat` that isn't personal data is also written to its history
      (`PhoenixKitConsole.History`), unless `history: false`

  Bounded: a key at most 120 characters, a body at most `Limits.item/0` bytes of JSON (a
  larger one is kept as an error card); NUL characters (which PostgreSQL text refuses) are
  removed from every string kept outside the JSON body. Unknown kinds are stored as they
  came (the page shows a plain card); nothing is rendered through code the site supplies.

  Items the manifest marks `personal_data` are always stored encrypted (`enc:v1`); when the
  console has no encryption key such an item is not stored at all (its card says so). Others
  are stored plainly unless `config :phoenix_kit_console, encrypt_snapshots: true` (the
  operator's choice). Whether an item is personal is read from the stored manifest, so a site
  that later sends a manifest saying otherwise changes it only from then on.
  """

  import Ecto.Query

  alias PhoenixKit.Integrations.Encryption
  alias PhoenixKitConsole.{Alerts, History, Limits}
  alias PhoenixKitConsole.Schemas.{Site, SiteLink, Snapshot}

  @max_per_site 200
  @max_deferred 1_000
  @attention_rank %{"ok" => 0, "warning" => 1, "error" => 2}

  @typedoc """
  What a check-in's payload came to: the keys not stored (to send again) and a refused
  manifest's reason, if any.
  """
  @type outcome :: %{deferred: [String.t()], refused: nil | map()}

  @doc """
  Stores what a check-in carried for `link` (which the caller holds locked). Returns
  `{link, outcome}`: the link with its manifest updated when one was stored, and what was
  not stored (`t:outcome/0`).

  Options: `history: false` (the live socket's frames write no history).
  """
  @spec store(SiteLink.t(), map(), keyword()) :: {SiteLink.t(), outcome()}
  def store(%SiteLink{} = link, %{} = body, opts \\ []) do
    {tombstones, values, over} = body |> Map.get("items") |> items()

    case store_manifest(link, body) do
      {:ok, link} ->
        {link, outcome} = store_values(link, tombstones, values, opts)
        {link, %{outcome | deferred: Enum.take(outcome.deferred ++ over, @max_deferred)}}

      {:refused, reason} ->
        # Tombstones only delete: safe without a manifest, and the site stops resending them.
        Enum.each(tombstones, fn {key, _} -> delete_item(link.site_uuid, key) end)
        refresh_attention(link.site_uuid)

        {link,
         %{
           deferred: (Enum.map(values, &elem(&1, 0)) ++ over) |> Enum.take(@max_deferred),
           refused: %{"manifest" => Atom.to_string(reason), "limit" => Limits.manifest()}
         }}
    end
  end

  defp store_values(link, tombstones, values, opts) do
    declared = declared_keys(link.manifest)
    personal = personal_keys(link.manifest)
    ops = ops_keys(link.manifest)

    Enum.each(tombstones, fn {key, _} -> delete_item(link.site_uuid, key) end)

    {kept, undeclared} = Enum.split_with(values, fn {key, _} -> MapSet.member?(declared, key) end)
    {kept, over} = Enum.split(kept, Limits.items())

    known = MapSet.new(keys_of(link.site_uuid))

    {_count, skipped} =
      Enum.reduce(kept, {MapSet.size(known), []}, fn {key, item}, {count, skipped} ->
        new? = not MapSet.member?(known, key)

        if new? and count >= @max_per_site do
          {count, [key | skipped]}
        else
          store_item(link.site_uuid, key, item, item_meta(key, personal, ops))
          {if(new?, do: count + 1, else: count), skipped}
        end
      end)

    # History only for what was stored (a key skipped over the cap has no snapshot), and
    # never from a live socket's frames.
    if Keyword.get(opts, :history, true) do
      skipped_set = MapSet.new(skipped)
      stored = Enum.reject(kept, fn {key, _} -> MapSet.member?(skipped_set, key) end)
      History.record(link.site_uuid, history_values(stored, personal))
    end

    refresh_attention(link.site_uuid)

    deferred =
      (Enum.map(undeclared, &elem(&1, 0)) ++ Enum.map(over, &elem(&1, 0)) ++ Enum.reverse(skipped))
      |> Enum.take(@max_deferred)

    {link, %{deferred: deferred, refused: nil}}
  end

  # The numbers of the stat values just stored, for their history.
  defp history_values(kept, personal) do
    for {key, %{"kind" => "stat", "data" => %{"value" => v}}} <- kept,
        is_number(v),
        key not in personal,
        do: {key, v}
  end

  defp item_meta(key, personal, ops),
    do: %{personal?: key in personal, sensitivity: if(key in ops, do: "ops", else: "business")}

  # `{:ok, link}` with the manifest stored (or none sent and the stored one current), or
  # `{:refused, reason}`. A partial manifest is never acknowledged: the site would stop
  # sending it and a personal item beyond a cut would be treated as an ordinary value.
  defp store_manifest(link, %{"manifest" => manifest, "manifest_hash" => hash})
       when is_list(manifest) and is_binary(hash) do
    with :ok <- clean_hash(hash),
         :ok <- manifest_size(manifest),
         {:ok, entries} <- manifest_entries(manifest) do
      {:ok, save_manifest(link, entries, hash)}
    end
  end

  defp store_manifest(_link, %{"manifest" => _}), do: {:refused, :invalid}

  # No manifest sent: values are classified by the stored one, which must be the one the
  # site has (an older console state, a restore, a manifest refused earlier).
  defp store_manifest(link, %{"manifest_hash" => hash}) do
    cond do
      clean_hash(hash) != :ok -> {:refused, :invalid}
      link.manifest_hash == hash -> {:ok, link}
      true -> {:refused, :needed}
    end
  end

  defp store_manifest(link, _body), do: {:ok, link}

  # Stored as sent (so it can be compared exactly): a short string with nothing to clean.
  defp clean_hash(hash) when is_binary(hash) and byte_size(hash) in 1..64 do
    if String.valid?(hash) and not String.contains?(hash, <<0>>),
      do: :ok,
      else: {:refused, :invalid}
  end

  defp clean_hash(_hash), do: {:refused, :invalid}

  defp manifest_size(manifest) do
    if length(manifest) > Limits.manifest(), do: {:refused, :too_large}, else: :ok
  end

  defp manifest_entries(entries) do
    # A declaration whose key is text but longer than a snapshot key may be is ignored, as
    # before: nothing can be stored under it, so ignoring it deletes nothing, and a site
    # whose core doesn't cap key length keeps its other items. Anything else unusable
    # refuses the manifest.
    usable = Enum.reject(entries, &overlong_key?/1)
    keys = Enum.map(usable, &(is_map(&1) && &1["key"]))

    cond do
      # Nothing left but declarations that were ignored: taken as an empty manifest it would
      # delete everything the site shared. A site meaning that sends an empty list.
      usable == [] and entries != [] ->
        {:refused, :invalid}

      # Every entry must name a key a snapshot can hold: one that can't is refused, never
      # dropped (dropping it would read as "no longer declared" and delete its data).
      not Enum.all?(keys, &valid_key?/1) ->
        {:refused, :invalid}

      length(Enum.uniq(keys)) != length(keys) ->
        {:refused, :duplicate_keys}

      # A privacy flag that isn't a boolean can't be trusted either way.
      Enum.any?(
        usable,
        &(Map.has_key?(&1, "personal_data") and not is_boolean(&1["personal_data"]))
      ) ->
        {:refused, :invalid}

      true ->
        {:ok, usable |> Enum.map(&sanitize_entry/1)}
    end
  end

  defp save_manifest(link, entries, hash) do
    declared = Enum.map(entries, & &1["key"])

    # Keys no longer declared take what is kept for them (reports send no tombstones, and a
    # site that withdraws keys without them would otherwise fill the per-site cap).
    repo().delete_all(
      from(s in Snapshot, where: s.site_uuid == ^link.site_uuid and s.item_key not in ^declared)
    )

    # History is plain numbers, never personal data: a key the manifest now marks personal
    # loses what was kept for it while it wasn't, like a key no longer declared.
    History.delete_undeclared(link.site_uuid, declared -- personal_keys(entries))

    # A value kept as operational stays so only while the manifest says so: one withdrawn,
    # or now marked business, is hidden from a level that sees operations only at once, not
    # when its snapshot expires. (Never the other way: a value collected as business turns
    # operational with the next one the site sends.)
    ops = ops_keys(entries)

    repo().update_all(
      from(s in Snapshot,
        where: s.site_uuid == ^link.site_uuid and s.sensitivity == "ops",
        where: s.item_key not in ^ops
      ),
      set: [sensitivity: "business"]
    )

    link
    |> Ecto.Changeset.change(manifest: entries, manifest_hash: hash)
    |> repo().update!()
  end

  @entry_fields ~w(key kind title description unit measure every sensitivity personal_data source renderer priority)

  defp sanitize_entry(entry) do
    entry
    |> Map.take(@entry_fields)
    |> Map.new(fn
      {k, v} when is_binary(v) -> {k, clean(v, 300)}
      {k, v} when is_boolean(v) -> {k, v}
      {k, _} -> {k, nil}
    end)
  end

  defp declared_keys(manifest),
    do: MapSet.new(for %{"key" => key} <- manifest || [], is_binary(key), do: key)

  defp personal_keys(manifest) do
    for %{"key" => key, "personal_data" => true} <- manifest || [], do: key
  end

  defp ops_keys(manifest) do
    for %{"key" => key, "sensitivity" => "ops"} <- manifest || [], do: key
  end

  # `{tombstones, values, over}`: tombstones up to the manifest limit (a site sends them in
  # batches), values up to twice the item limit (the rest can't be stored this time anyway),
  # and the keys of everything past those caps, which the reply lists as deferred so the
  # site sends them again rather than believing them delivered.
  defp items(%{} = items) do
    {tombstones, values} =
      items
      |> Enum.filter(fn {k, v} -> valid_key?(k) and is_map(v) end)
      |> Enum.split_with(fn {_k, v} -> Map.get(v, "tombstone") == true end)

    {tombstones, late_tombstones} = Enum.split(tombstones, Limits.manifest())
    {values, late_values} = Enum.split(values, 2 * Limits.items())
    {tombstones, values, Enum.map(late_tombstones ++ late_values, &elem(&1, 0))}
  end

  defp items(_), do: {[], [], []}

  defp overlong_key?(%{"key" => key}) when is_binary(key),
    do: byte_size(key) > 120 and String.valid?(key) and not String.contains?(key, <<0>>)

  defp overlong_key?(_entry), do: false

  defp valid_key?(key),
    do:
      is_binary(key) and byte_size(key) in 1..120 and String.valid?(key) and
        not String.contains?(key, <<0>>)

  defp delete_item(site_uuid, key) do
    repo().delete_all(
      from(s in Snapshot, where: s.site_uuid == ^site_uuid and s.item_key == ^key)
    )

    History.delete_key(site_uuid, key)
  end

  defp store_item(site_uuid, key, item, %{personal?: personal?, sensitivity: sensitivity}) do
    json = JSON.encode!(item)

    # Too large to keep: the card says so instead of silently showing nothing.
    {encoding, body, error} =
      if byte_size(json) <= Limits.item(),
        do: encode(json, personal?),
        else: {"json", nil, "not stored: larger than 64 KB"}

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    repo().insert!(
      %Snapshot{
        site_uuid: site_uuid,
        item_key: key,
        kind: text(item["kind"]),
        encoding: encoding,
        body: body,
        attention: attention(item["attention"]),
        sensitivity: sensitivity,
        # A site's error message may itself contain personal data. When the
        # body is encrypted, read the message from there instead of copying it.
        error: error || if(encoding == "json", do: text(item["error"], 200)),
        collected_at: collected_at(item["at"]),
        inserted_at: now,
        updated_at: now
      },
      on_conflict:
        {:replace,
         [:kind, :encoding, :body, :attention, :sensitivity, :error, :collected_at, :updated_at]},
      conflict_target: [:site_uuid, :item_key]
    )
  end

  # `{encoding, body, error}`. Personal data never falls back to plain text: without an
  # encryption key it isn't stored, and the card says why. Other items asked to be encrypted
  # by the operator's setting do fall back, as the rest of PhoenixKit does.
  defp encode(json, personal?) do
    if personal? or Application.get_env(:phoenix_kit_console, :encrypt_snapshots, false) do
      case Encryption.encrypt_value(json) do
        "enc:v1:" <> _ = enc -> {"enc:v1", enc, nil}
        _plain when personal? -> {"json", nil, "not stored: this console has no encryption key"}
        _plain -> {"json", json, nil}
      end
    else
      {"json", json, nil}
    end
  end

  @max_report 256 * 1024

  @doc """
  Keeps the last answer `link`'s site gave to its report `key` for the default period, so
  the report shows at once (marked with its time) while the site isn't connected. Stored as
  the report's snapshot (kind `"report"`, encrypted like any item when the manifest or the
  operator asks), only for a key the manifest declares as a report.
  """
  @spec store_report(SiteLink.t(), String.t(), map()) :: :ok
  def store_report(%SiteLink{uuid: uuid}, key, %{} = data) when is_binary(key) do
    json = JSON.encode!(%{"kind" => "report", "data" => data})

    if byte_size(json) <= @max_report and PhoenixKitConsole.enabled?() do
      repo().transaction(fn -> store_report_locked(uuid, key, json) end)
    end

    :ok
  end

  # The page's copy can predate an unlink or a change to what is shared.
  # Serialize with both, including changes to the report's privacy settings.
  defp store_report_locked(uuid, key, json) do
    query =
      from(l in SiteLink, where: l.uuid == ^uuid and l.status == "active", lock: "FOR UPDATE")

    with %SiteLink{} = link <- repo().one(query),
         %{} = entry <- Enum.find(link.manifest, &(&1["key"] == key and &1["kind"] == "report")),
         keys = keys_of(link.site_uuid),
         true <- length(keys) < @max_per_site or key in keys do
      save_report(link.site_uuid, key, entry, json)
    end
  end

  defp save_report(site_uuid, key, entry, json) do
    sensitivity = if entry["sensitivity"] == "ops", do: "ops", else: "business"

    with {encoding, body, nil} <- encode(json, entry["personal_data"] == true) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      repo().insert!(
        %Snapshot{
          site_uuid: site_uuid,
          item_key: key,
          kind: "report",
          encoding: encoding,
          body: body,
          sensitivity: sensitivity,
          collected_at: now,
          inserted_at: now,
          updated_at: now
        },
        on_conflict:
          {:replace,
           [
             :kind,
             :encoding,
             :body,
             :attention,
             :error,
             :sensitivity,
             :collected_at,
             :updated_at
           ]},
        conflict_target: [:site_uuid, :item_key]
      )
    end
  end

  @doc "The kept answer of `site_uuid`'s report `key`: `{data, at}` or nil."
  @spec report(String.t(), String.t()) :: {map(), DateTime.t()} | nil
  def report(site_uuid, key) do
    with %Snapshot{} = snap <-
           repo().one(
             from(s in Snapshot,
               where: s.site_uuid == ^site_uuid and s.item_key == ^key and s.kind == "report"
             )
           ),
         {:ok, %{"data" => %{} = data}} <- decode(snap) do
      {data, snap.collected_at}
    else
      _ -> nil
    end
  end

  defp keys_of(site_uuid),
    do: repo().all(from(s in Snapshot, where: s.site_uuid == ^site_uuid, select: s.item_key))

  @doc false
  # A string as the console keeps it outside a JSON body: at most `max` characters, no NUL.
  # Counted in code points, as varchar(n) counts: a grapheme can hold several.
  def clean(v, max) when is_binary(v) do
    if String.valid?(v) do
      v
      # At most 4 bytes a code point: a long string isn't split whole into a list first.
      |> binary_part(0, min(byte_size(v), max * 4 + 4))
      |> trim_partial()
      |> String.replace(<<0>>, "")
      |> String.codepoints()
      |> Enum.take(max)
      |> Enum.join()
    end
  end

  def clean(_, _), do: nil

  # A cut may end inside a code point: drop the incomplete tail.
  defp trim_partial(bin) do
    if String.valid?(bin), do: bin, else: trim_partial(binary_part(bin, 0, byte_size(bin) - 1))
  end

  @doc "The item map stored in a snapshot (`{:error, :unreadable}` when it can't be read)."
  @spec decode(Snapshot.t()) :: {:ok, map()} | {:error, :unreadable}
  def decode(%Snapshot{encoding: "enc:v1", body: body}) do
    with {:ok, json} when is_binary(json) <- Encryption.decrypt_value(body),
         {:ok, %{} = map} <- JSON.decode(json) do
      {:ok, map}
    else
      _ -> {:error, :unreadable}
    end
  end

  def decode(%Snapshot{body: body}) do
    case JSON.decode(body || "") do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, :unreadable}
    end
  end

  @doc "The snapshots of a site, by item key."
  @spec for_site(String.t()) :: [Snapshot.t()]
  def for_site(site_uuid),
    do: repo().all(from(s in Snapshot, where: s.site_uuid == ^site_uuid, order_by: s.item_key))

  @doc "Deletes every snapshot of a site, its history, alerts and notices (an owner's revoke, a purge)."
  @spec delete_for_site(String.t()) :: non_neg_integer()
  def delete_for_site(site_uuid) do
    {n, _} = repo().delete_all(from(s in Snapshot, where: s.site_uuid == ^site_uuid))
    History.delete_for_site(site_uuid)
    Alerts.delete_for_site(site_uuid)
    PhoenixKitConsole.Notices.delete_for_site(site_uuid)
    refresh_attention(site_uuid)
    n
  end

  @doc """
  Deletes snapshots not updated for the retention period: an item a site stopped sending
  without a tombstone, a site that went quiet. **Off by default**: it deletes nothing (`0`)
  unless an admin switched it on (`PhoenixKitConsole.Retention`).
  """
  @spec prune() :: non_neg_integer()
  def prune do
    case retention_days() do
      nil -> 0
      days -> prune_older_than(days)
    end
  end

  @doc "The snapshot retention in days while switched on, else nil (kept until deleted by hand)."
  @spec retention_days() :: pos_integer() | nil
  def retention_days, do: PhoenixKitConsole.Retention.snapshot_retention_days()

  defp prune_older_than(days) do
    cutoff = DateTime.utc_now() |> DateTime.add(-days * 86_400) |> DateTime.truncate(:second)

    {n, rows} =
      repo().delete_all(from(s in Snapshot, where: s.updated_at < ^cutoff, select: s.site_uuid))

    # Alerts and notices stay: they are not snapshots.
    rows
    |> Enum.uniq()
    |> Enum.each(&refresh_attention/1)

    n
  end

  @doc false
  def refresh_attention(site_uuid) do
    rows =
      from(s in Snapshot,
        where: s.site_uuid == ^site_uuid and not is_nil(s.attention),
        group_by: [s.attention, s.sensitivity],
        select: {s.attention, s.sensitivity}
      )
      |> repo().all()

    repo().update_all(from(s in Site, where: s.uuid == ^site_uuid),
      set: [
        attention: worst(Enum.map(rows, &elem(&1, 0))),
        ops_attention: worst(for {a, "ops"} <- rows, do: a)
      ]
    )
  end

  defp worst(attentions) do
    worst = Enum.max_by(attentions, &Map.get(@attention_rank, &1, -1), fn -> nil end)
    if worst in Map.keys(@attention_rank), do: worst
  end

  defp attention(a) when a in ["ok", "warning", "error"], do: a
  defp attention(_), do: nil

  # Within 2000–2200: PostgreSQL's timestamp range is far wider, but a site's clock isn't.
  defp collected_at(ts) when is_integer(ts) and ts > 946_684_800 and ts < 7_258_118_400 do
    case DateTime.from_unix(ts) do
      {:ok, dt} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  defp collected_at(_), do: nil

  defp text(v, max), do: clean(v, max)

  defp text(v), do: text(v, 20) || "unknown"

  defp repo, do: PhoenixKit.RepoHelper.repo()
end
