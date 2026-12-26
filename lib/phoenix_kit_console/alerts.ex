defmodule PhoenixKitConsole.Alerts do
  @moduledoc """
  The console's own alert: **"site stopped checking in"** (`"console.stale"`), the one
  thing a site can't say for itself. What a site has to say, it says with notices
  (`PhoenixKitConsole.Notices`); this module raises nothing from what a site sends.

  `sweep/1` (every 5 minutes from `PhoenixKitConsole.PruneWorker`) fires it when an active
  site has not checked in for max(3 delays, 10 minutes); the site's next accepted
  check-in (`checked_in/1`) ends it. Nothing fires until the console itself has been up for
  that long, or a deploy would mark every site stale.

  ## Notices

  A transition writes its notice as an Oban job (`PhoenixKitConsole.AlertNotifyWorker`) in
  the same transaction, unique per alert, generation and transition. The job tells the
  owners and operators of the site's organisation (never viewers), minus those who muted
  the site, within the caps (`Limits`); the text is the console's own. An opening notice
  within 15 minutes of the alert's last one (`alert_cooldown_seconds`) is held back and goes
  at the next sweep while the site is still silent.

  The owners' switch (`sites.alerts_enabled`) turns this alert off for a site; a person's
  mute (`set_muted/4`, kind `"alerts"`) silences it for that person. Muting a site's notices
  (kind `"notices"`) is separate, so a noisy site's notices can be muted without losing the
  one signal a dead site still gives.

  ## Deletion

  Nothing here is deleted on a timer. An alert row goes with the site's data (an owner's
  revoke, a purge, the organisation retired). A site that unlinks itself keeps it, closed
  (`unlinked`).
  """
  use Gettext, backend: PhoenixKitConsole.Gettext

  import Ecto.Query

  require Logger

  alias PhoenixKitConsole.{AlertNotifyWorker, Limits, Snapshots}
  alias PhoenixKitConsole.Schemas.{Alert, AlertMute, Site, SiteLink}

  @stale_key "console.stale"
  @min_quiet 600

  @doc "The key of the console's \"site stopped checking in\" alert."
  @spec stale_key() :: String.t()
  def stale_key, do: @stale_key

  @doc "The quiet before a held-back opening notice may go (`alert_cooldown_seconds`, 900)."
  @spec cooldown() :: pos_integer()
  def cooldown, do: Limits.config(:alert_cooldown_seconds, 900)

  defp ensure_row(link, key, threshold, source) do
    now = now()

    repo().insert!(
      %Alert{
        site_uuid: link.site_uuid,
        link_uuid: link.uuid,
        alert_key: key,
        source: source,
        threshold: threshold,
        last_observed_at: now,
        inserted_at: now,
        updated_at: now
      },
      on_conflict: [set: [threshold: threshold, updated_at: now]],
      conflict_target: [:site_uuid, :alert_key]
    )

    alert = repo().get_by!(Alert, site_uuid: link.site_uuid, alert_key: key)
    relinked(alert, link)
  end

  # A new link (the site linked again) starts its alert afresh.
  defp relinked(%Alert{link_uuid: uuid} = alert, %SiteLink{uuid: uuid}), do: alert

  defp relinked(alert, link) do
    alert
    |> Ecto.Changeset.change(%{
      link_uuid: link.uuid,
      last_observed_at: now(),
      state: "ok",
      opened_at: nil,
      confirmed_at: nil,
      pending_notice_after: nil
    })
    |> repo().update!()
  end

  # A new incident's notice: now, or held back while the last one is recent.
  defp open_notice(a, changes, generation, now) do
    held = a.notified_at && DateTime.diff(now, a.notified_at) < cooldown()

    if held,
      do: {Map.put(changes, :pending_notice_after, DateTime.add(a.notified_at, cooldown())), nil},
      else: {Map.merge(changes, sent(generation, now)), "firing"}
  end

  defp sent(generation, now),
    do: %{notified_at: now, notified_generation: generation, pending_notice_after: nil}

  defp due?(nil, _now), do: false
  defp due?(at, now), do: DateTime.compare(now, at) != :lt

  @doc "An accepted check-in of `link` (locked by the caller): its \"stale\" alert ends."
  @spec checked_in(SiteLink.t()) :: :ok
  def checked_in(%SiteLink{} = link) do
    case repo().get_by(Alert, site_uuid: link.site_uuid, alert_key: @stale_key) do
      %Alert{state: "firing"} = alert ->
        resolve_console(alert, "resolved", now())

      _ ->
        :ok
    end

    :ok
  end

  defp resolve_console(alert, reason, now) do
    notice = if alert.notified_generation == alert.generation, do: "resolved"

    alert =
      alert
      |> Ecto.Changeset.change(
        state: "ok",
        closed_at: now,
        close_reason: reason,
        pending_notice_after: nil
      )
      |> repo().update!()

    if notice, do: enqueue(alert, notice)
    :ok
  end

  # ── the console's own ──────────────────────────────────────────────────

  @doc """
  Raises the console's own alert (sites that stopped checking in). Nothing while the
  console has been up for less than max(3 delays, 10 minutes) (`:uptime` in seconds
  overrides the node's, `:now` the clock, for tests).
  """
  @spec sweep(keyword()) :: :ok
  def sweep(opts \\ []) do
    now = Keyword.get(opts, :now, now())
    uptime = Keyword.get_lazy(opts, :uptime, &uptime/0)

    # A site that was silent while the console was down hasn't missed a check-in until
    # its quiet time has passed since the console came back.
    booted = DateTime.add(now, -uptime)

    if uptime >= quiet(PhoenixKitConsole.CheckIns.default_delay()) do
      Enum.each(candidates(now), &sweep_link_safely(&1, now, booted))
    end

    :ok
  rescue
    e ->
      Logger.warning("[PhoenixKitConsole] the alert sweep failed: #{inspect(e.__struct__)}")
      :ok
  end

  # One site's failure doesn't skip the others.
  defp sweep_link_safely(link_uuid, now, booted) do
    sweep_link(link_uuid, now, booted)
  rescue
    e ->
      Logger.warning(
        "[PhoenixKitConsole] the alert sweep of a link failed: #{inspect(e.__struct__)}"
      )

      :ok
  end

  defp uptime do
    {ms, _} = :erlang.statistics(:wall_clock)
    div(ms, 1000)
  end

  defp quiet(delay), do: max(3 * (delay || 60), @min_quiet)

  # Active links of active sites that alert, checked in at least once.
  defp candidates(_now) do
    repo().all(
      from(l in SiteLink,
        join: s in Site,
        on: s.uuid == l.site_uuid,
        where: l.status == "active" and s.status == "active" and s.alerts_enabled == true,
        where: not is_nil(l.last_check_in_at),
        select: l.uuid
      )
    )
  end

  defp sweep_link(link_uuid, now, booted) do
    repo().transaction(fn ->
      with %SiteLink{status: "active"} = link <-
             repo().one(from(l in SiteLink, where: l.uuid == ^link_uuid, lock: "FOR UPDATE")),
           do: sweep_locked(link, now, booted)
    end)
  end

  defp sweep_locked(link, now, booted) do
    quiet = quiet(link.last_delay)
    since = later(link.last_check_in_at, booted)

    cond do
      not alerts_enabled?(link.site_uuid) ->
        :ok

      DateTime.diff(now, since) > quiet ->
        fire_console(link, @stale_key, now, link.last_check_in_at)

      # The site checks in: its "stopped checking in" ends even if its payloads keep
      # failing (`checked_in/1` runs in the payload step).
      true ->
        checked_in(link)
    end
  end

  defp later(a, b), do: if(DateTime.compare(a, b) == :lt, do: b, else: a)

  defp fire_console(link, key, now, since) do
    alert = ensure_row(link, key, "error", "console")

    if alert.state != "firing" do
      generation = alert.generation + 1

      changes = %{
        state: "firing",
        generation: generation,
        opened_at: since,
        confirmed_at: now,
        closed_at: nil,
        close_reason: nil,
        suppressed_count: 0,
        incidents_total: alert.incidents_total + 1
      }

      {changes, notice} = open_notice(alert, changes, generation, now)
      alert = alert |> Ecto.Changeset.change(changes) |> repo().update!()
      if notice, do: enqueue(alert, notice)
    else
      if due?(alert.pending_notice_after, now) do
        alert = alert |> Ecto.Changeset.change(sent(alert.generation, now)) |> repo().update!()
        enqueue(alert, "firing")
      end
    end
  end

  # ── closing and deleting ───────────────────────────────────────────────

  @doc "Closes every alert of a site, with `reason` (`unlinked`, `disabled`). No notices."
  @spec close_site(String.t(), String.t()) :: :ok
  def close_site(site_uuid, reason) do
    repo().update_all(
      from(a in Alert, where: a.site_uuid == ^site_uuid and a.state != "closed"),
      set: [
        state: "closed",
        close_reason: reason,
        closed_at: now(),
        bad_count: 0,
        good_count: 0,
        pending_notice_after: nil,
        updated_at: now()
      ]
    )

    :ok
  end

  @doc "Deletes every alert and mute of a site (its data went: an owner's revoke, a purge)."
  @spec delete_for_site(String.t()) :: :ok
  def delete_for_site(site_uuid) do
    repo().delete_all(from(a in Alert, where: a.site_uuid == ^site_uuid))
    repo().delete_all(from(m in AlertMute, where: m.site_uuid == ^site_uuid))
    :ok
  end

  # ── reading, muting, the owners' switch ────────────────────────────────

  @doc "The site's \"stopped checking in\" alert while it fires, else nil."
  @spec firing(String.t()) :: Alert.t() | nil
  def firing(site_uuid) do
    repo().one(
      from(a in Alert,
        where: a.site_uuid == ^site_uuid and a.alert_key == @stale_key and a.state == "firing"
      )
    )
  end

  @doc "The sites among `site_uuids` that stopped checking in (`%{site_uuid => 1}`)."
  @spec firing_counts([String.t()]) :: %{String.t() => pos_integer()}
  def firing_counts([]), do: %{}

  def firing_counts(site_uuids) do
    from(a in Alert,
      join: s in Site,
      on: s.uuid == a.site_uuid,
      where: a.site_uuid in ^site_uuids and a.state == "firing" and a.alert_key == @stale_key,
      where: s.alerts_enabled == true,
      group_by: a.site_uuid,
      select: {a.site_uuid, count(a.uuid)}
    )
    |> repo().all()
    |> Map.new()
  end

  @mute_kinds ~w(alerts notices)

  @doc """
  Whether `user_uuid` muted `site_uuid`'s `kind` (`"alerts"`: stopped checking in;
  `"notices"`: what the site sends).
  """
  @spec muted?(String.t(), String.t() | nil, String.t()) :: boolean()
  def muted?(site_uuid, user_uuid, kind \\ "alerts")

  def muted?(site_uuid, user_uuid, kind) when is_binary(user_uuid),
    do:
      repo().exists?(
        from(m in AlertMute,
          where: m.site_uuid == ^site_uuid and m.user_uuid == ^user_uuid and m.kind == ^kind
        )
      )

  def muted?(_site_uuid, _user_uuid, _kind), do: false

  @doc "The sites among `site_uuids` whose `kind` `user_uuid` muted."
  @spec muted_sites(String.t(), [String.t()], String.t()) :: MapSet.t()
  def muted_sites(user_uuid, site_uuids, kind \\ "alerts") do
    from(m in AlertMute,
      where: m.user_uuid == ^user_uuid and m.site_uuid in ^site_uuids and m.kind == ^kind,
      select: m.site_uuid
    )
    |> repo().all()
    |> MapSet.new()
  end

  @doc """
  Mutes (or unmutes) one kind of `site`'s notifications for the person: `"alerts"` (stopped
  checking in) or `"notices"` (what the site sends). Each on its own. Anyone who sees the
  site may.
  """
  @spec set_muted(Site.t(), map(), boolean(), String.t()) :: :ok
  def set_muted(site, user, muted?, kind \\ "alerts")

  def set_muted(%Site{uuid: site_uuid}, %{uuid: user_uuid}, true, kind)
      when kind in @mute_kinds do
    repo().insert!(
      %AlertMute{site_uuid: site_uuid, user_uuid: user_uuid, kind: kind, inserted_at: now()},
      on_conflict: :nothing,
      conflict_target: [:site_uuid, :user_uuid, :kind]
    )

    :ok
  end

  def set_muted(%Site{uuid: site_uuid}, %{uuid: user_uuid}, false, kind)
      when kind in @mute_kinds do
    repo().delete_all(
      from(m in AlertMute,
        where: m.site_uuid == ^site_uuid and m.user_uuid == ^user_uuid and m.kind == ^kind
      )
    )

    :ok
  end

  @doc """
  The owners' switch: the "stopped checking in" alert of `site` on or off for everyone (`{:error, :forbidden}` for
  anyone but an owner). Off closes what is firing, with no notices.
  """
  @spec set_enabled(Site.t(), map(), boolean()) :: :ok | {:error, :forbidden}
  def set_enabled(%Site{} = site, actor, on?) when is_boolean(on?) do
    PhoenixKitConsole.Orgs.with_lock(site.org_uuid, fn ->
      if PhoenixKitConsole.Authz.can?(actor, :manage_alerts, site),
        do: switch(site, on?),
        else: {:error, :forbidden}
    end)
  end

  defp switch(site, on?) do
    repo().update_all(from(s in Site, where: s.uuid == ^site.uuid),
      set: [alerts_enabled: on?, updated_at: now()]
    )

    # Off closes what fires, with no notice.
    unless on?, do: close_site(site.uuid, "disabled")

    :ok
  end

  @doc """
  Sends `user` a test alert for `site` through the real notification path (the bell, and
  every channel the person turned on for Site alerts). Owners and operators only, at most
  once per person per 10 minutes (`{:error, :too_soon}`).
  """
  @spec send_test(Site.t(), map()) :: :ok | {:error, :forbidden | :disabled | :too_soon}
  def send_test(%Site{} = site, %{uuid: user_uuid} = user) do
    cond do
      not PhoenixKitConsole.Authz.can?(user, :receive_alerts, site) ->
        {:error, :forbidden}

      # Read now: the page's copy of the site may predate an owner's switch.
      not alerts_enabled?(site.uuid) ->
        {:error, :disabled}

      AlertNotifyWorker.recent_test?(user_uuid) ->
        {:error, :too_soon}

      true ->
        AlertNotifyWorker.send_test_once(site, user_uuid)
    end
  end

  # ── text ───────────────────────────────────────────────────────────────

  @url ~r<\S*://\S*|\bwww\.\S*|\bmailto:\S*|\b[\w\-]+(\.[\w\-]+)+/\S*|\b\d{1,3}(\.\d{1,3}){3}\b>iu
  # A bare domain (`evil.example`): out of an item's title, kept in a site's name.
  @domain ~r/\b[\w\-]+(\.[\w\-]+)*\.[a-z]{2,}\b/iu
  # C0/C1 controls, and the bidirectional marks and isolates a hostile name could use to
  # reorder the text around it.
  @controls ~r/[\x{0000}-\x{001F}\x{007F}-\x{009F}\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}\x{061C}]/u

  @doc """
  A site's text as a notification may carry it: at most 80 characters, no control or
  bidirectional characters, no line breaks, nothing that looks like a link (`scheme://…`,
  `www.…`, `mailto:…`, `domain.tld/…`, and a bare `domain.tld` unless `domains: true`, for
  a site's name). nil when nothing is left.
  """
  @spec clean_title(term(), keyword()) :: String.t() | nil
  def clean_title(text, opts \\ [])

  def clean_title(text, opts) when is_binary(text) do
    cleaned =
      text
      |> Snapshots.clean(400)
      |> to_string()
      |> String.replace(@controls, " ")
      |> String.replace(@url, "")
      |> then(&if(opts[:domains], do: &1, else: String.replace(&1, @domain, "")))
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> String.codepoints()
      |> Enum.take(80)
      |> Enum.join()
      |> String.trim()

    if cleaned == "", do: nil, else: cleaned
  end

  def clean_title(_text, _opts), do: nil

  # ── helpers ────────────────────────────────────────────────────────────

  @doc """
  Runs `fun` under a savepoint of the caller's transaction: a failure is logged and rolled
  back to the savepoint, so the rest of the transaction (the values a check-in carried)
  still commits.
  """
  @spec safely((-> any())) :: :ok
  def safely(fun) do
    if repo().in_transaction?(), do: savepoint(fun), else: own_transaction(fun)
  end

  defp own_transaction(fun) do
    repo().transaction(fn -> fun.() end)
    :ok
  rescue
    e ->
      Logger.warning("[PhoenixKitConsole] updating alerts failed: #{inspect(e.__struct__)}")
      :ok
  end

  defp savepoint(fun) do
    repo().query!("SAVEPOINT pkc_alerts", [], log: false)

    try do
      fun.()
      repo().query!("RELEASE SAVEPOINT pkc_alerts", [], log: false)
      :ok
    rescue
      e ->
        repo().query!("ROLLBACK TO SAVEPOINT pkc_alerts", [], log: false)
        repo().query!("RELEASE SAVEPOINT pkc_alerts", [], log: false)
        Logger.warning("[PhoenixKitConsole] updating alerts failed: #{inspect(e.__struct__)}")
        :ok
    end
  end

  # A plain insert: a unique job takes a nested transaction, whose failure would mark the
  # check-in's whole transaction for rollback past the savepoint. The worker is idempotent.
  defp enqueue(%Alert{} = alert, transition) do
    %{"alert_uuid" => alert.uuid, "generation" => alert.generation, "transition" => transition}
    |> AlertNotifyWorker.new()
    |> Oban.insert!()
  end

  defp alerts_enabled?(site_uuid),
    do: repo().exists?(from(s in Site, where: s.uuid == ^site_uuid and s.alerts_enabled == true))

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)
  defp repo, do: PhoenixKit.RepoHelper.repo()
end
