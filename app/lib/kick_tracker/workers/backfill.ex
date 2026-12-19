defmodule KickTracker.Workers.Backfill do
  @moduledoc """
  Fills our gaps from the shadow collector (project.md §10.5), every 5
  minutes on the collecting node, when `SHADOW_DATABASE_URL` is set.

  For each channel and source (`api`, `subscribers`, `followers`) over the
  last `BACKFILL_DAYS`, `Collector.BackfillPlan` finds our holes (from our
  own coverage only) inside what the shadow vouches for and settled on
  both sides, and decides which of the shadow's readings to copy. They are
  inserted here on their natural keys, so a row we have always wins. Every
  read of a pass is of one snapshot of the shadow's database
  (`Remote.snapshot/2`; a pass asks its connection's isolation level
  first, and doesn't run at read committed), so the periods the shadow
  vouches for, its readings and its streams are of the same moment; a
  connection lost on the way is not replaced, and the read that finds it
  gone ends the pass.

  **Chat is not filled.** A chat minute is a count our own writer adds to
  and recounts from its chatters' rows, also when a journal is replayed
  long after: a copy of the shadow's count beside that was not made safe,
  so a hole in chat stays a hole (project.md §10.5, "Known limits"). No
  pass reads or writes a chat table, a user or chat coverage.

  **Streams are our collection's alone.** The pass never inserts, ends,
  reopens or otherwise writes a `streams` or `stream_changes` row, and
  never goes through `Collector.Ops` (whose reading operations record the
  stream they name): the channel's process holds each stream's state in
  memory, and a second writer behind its back can't be kept in step with
  it. A viewer reading is copied only into a stream we already have (the
  same `started_at`, Kick's own); one of a stream we lack is left out,
  with no coverage, so it stays a hole and is looked at again every pass
  of the lookback, and copied once our collection has recorded the stream
  (from Kick's events, or seeing it live). What waits is counted
  (`skipped`) and logged when the number changes. So a mistake here can
  leave a hole, never a stream that isn't one or a live channel that isn't
  live.

  Settled means no collector may still write there: before our journal's
  oldest pending write, and before the earliest time another collector's
  journal may hold one (from the `collector_nodes` heartbeats: what was
  pending at its last heartbeat, or else the heartbeat itself). Another
  collector's journal that couldn't be asked holds everything back; with
  our own unknown, only holes a period of ours has closed are filled. A
  collector unheard of for a day (`@gone_after`) no longer holds anything
  back: its journal is taken as lost. One never seen (no row) can't be
  counted at all.

  Coverage recorded here (`collector = 'shadow'`) vouches only for what
  was copied with it, in the same transaction: one reading at `t` is
  `from_at = to_at = t`. Where the shadow saw the channel offline, the
  API's settled holes are recorded too: working polls, no stream of the
  shadow's (whether we have it or not) and no reading of its within a
  cadence before, so the cadence after a reading left out for want of its
  stream stays a hole with it. A category the shadow's readings name and
  we lack is inserted before the transaction, each in a statement of its
  own, and one we have is never rewritten. A second pass over the same
  input copies, records, rewrites and queues nothing.

  Each channel and source is applied in a transaction of its own, which
  inserts rows and changes none: besides the locks on its own new rows it
  takes the key-share locks of their foreign keys, which wait for no
  write our collection makes. One failing is logged as an error and
  rolled back, and the others go on. A piece has no time limit of its own
  (a transaction's doesn't count inside the connection the pass keeps);
  the pass's ten minutes are the only one, for its reads and its writes
  alike.
  The rollup job for what a piece copied is inserted in that same
  transaction: it exists if and only if the rows do, whatever fails or
  dies afterwards. It names its channel (only that channel's hours are
  rebuilt), the span of what was copied (a viewer reading and the
  outlier window either side of it, where a neighbour's flag or weight
  can change; a follower reading thirty minutes either side), and every
  stream a copied reading is of, whose statistics are rebuilt whole
  (computations of one stream take turns, `Rollups.stream_stats/1`, and
  so do the flags the hours are rebuilt from: the job that read first
  can't write over a later one). Subscriber readings feed no rollup. The
  jobs wait in a queue of their own, `backfill`: a build from before they
  named their channel would rebuild every channel for each of them, and
  doesn't run that queue, so after a rollback they wait for a build that
  does. The job is tried `@rollup_attempts` times, each wait about twice
  the last, over some twelve days; one that fails them all is Oban's to
  show, and `mix kick_tracker.rebuild` the remedy. One its node died
  under would stay "executing" for good, as nothing here rescues Oban's
  orphans: each run of this worker makes those of this queue available
  again, an hour past the time `Workers.Reprocess` allows a job.

  Failures are counted in the pass's summary (`failed`) and kept on the
  shadow's row (`failed_passes` in a row and `failing_since`, until a pass
  fails nothing); the alerts raise three failed passes in a row. A pass
  held back by a journal it couldn't ask says so (`blocked`, the
  collectors', `"self"` for ours), and keeps the failure count as it was;
  the alerts raise being held back for a day (`blocked_since`). A read of
  the shadow that fails ends the pass (ten minutes for all of them, one
  for each); what was committed before it stays, with its rollup jobs.

  Only the shadow's polled readings are filled: viewers, subscriber and
  follower totals. Streams, their ends and their title and category
  changes are never taken from it. Webhook events are the receivers' (a
  backup receiver spools them, §15.2). Removed channels stay removed. The
  shadow's own state, as of the pass's start, is recorded as the
  `collector_nodes` row `shadow`, for the health page and the alerts.
  """

  use Oban.Worker, queue: :kick, max_attempts: 1, unique: [period: 240]

  require Logger

  alias KickTracker.{Collector, Health, Metrics, Repo, Stats}
  alias KickTracker.Collector.{BackfillPlan, Journal, Remote}
  alias KickTracker.Workers.Reprocess

  # What is filled: the polled readings. Not chat (the moduledoc).
  @sources ~w(api subscribers followers)
  # How long a source's latest writes are left to the collectors (ours
  # and the shadow's) before they count as final, in seconds.
  @settle_s 120
  # One pass at a time, across nodes (advisory lock class, key).
  @lock {4243, 1}
  # Oban's usual maximum: with its backoff (15 + 2^attempt seconds), the
  # last attempt comes twelve days after the first.
  @rollup_attempts 20
  # The rollup jobs' own queue. Not `kick`: `Workers.Reprocess` as it was
  # before these jobs named their channel would rebuild every channel for
  # each of them, and a build that old doesn't run this queue.
  @rollup_queue :backfill
  # How far from a copied viewer reading a figure of another can change
  # (a whole second past the outlier window, which counts in seconds).
  @reach_s Metrics.Outliers.max_gap_s() + 1

  @impl Oban.Worker
  def perform(_job) do
    requeue_orphans!()

    case Collector.config(:shadow_database_url) do
      nil ->
        :ok

      url ->
        case Remote.snapshot(url, &run/1) do
          {:ok, summary} ->
            if summary.filled > 0,
              do:
                Logger.info(
                  "backfill: #{summary.filled} filled from the shadow: #{inspect(summary)}"
                )

            :ok

          {:error, reason} ->
            Logger.warning("backfill: the shadow can't be read: #{inspect(reason, limit: 5)}")
            :ok
        end
    end
  end

  @impl Oban.Worker
  def timeout(_job), do: :timer.minutes(10)

  @doc false
  # Public for tests: one pass with a query function on the shadow's
  # database, `Remote.snapshot/2`'s: every read of the pass has to see one
  # snapshot. Options (test seams): `now:`, and `journal:`, a function
  # answering like `Journal.pending/0`. The ten minutes are the whole
  # pass's: nothing run on this connection can have a time limit of its
  # own. Returns `%{filled: n, ...}`;
  # `locked: true` (and nothing filled) when another pass holds the lock.
  def run(shadow, opts \\ []) do
    Repo.checkout(
      fn ->
        {class, key} = @lock

        if Repo.query!("SELECT pg_try_advisory_lock($1, $2)", [class, key]).rows == [[true]] do
          try do
            pass(shadow, opts)
          after
            Repo.query!("SELECT pg_advisory_unlock($1, $2)", [class, key])
          end
        else
          %{filled: 0, failed: 0, skipped: 0, blocked: [], locked: true}
        end
      end,
      timeout: :timer.minutes(10)
    )
  end

  defp pass(shadow, opts) do
    # Not a plain connection's reads, each of its own moment (this
    # catches the wrong caller; `Remote.snapshot/2` is what pins them).
    if shadow.("SHOW transaction_isolation", []) != [["repeatable read"]],
      do: raise("the shadow isn't being read in one snapshot (Remote.snapshot/2)")

    now = Keyword.get_lazy(opts, :now, fn -> hd(hd(Repo.query!("SELECT now()").rows)) end)
    journal = Keyword.get(opts, :journal, &Journal.pending/0).()
    others = other_journals()

    ctx = %{
      shadow: shadow,
      now: now,
      lookback: DateTime.add(now, -Collector.config(:backfill_days, 7), :day),
      horizon:
        case journal do
          {:ok, %{oldest_at: oldest}} -> oldest
          :unavailable -> :unavailable
        end,
      bound: elem(others, 0)
    }

    # Collectors whose journal is unknown: what they hold back waits.
    blocked = if(journal == :unavailable, do: ["self"], else: []) ++ elem(others, 1)

    ctx = Map.put(ctx, :theirs, shadow_periods(shadow, ctx.lookback))

    {filled, failed, lacking} =
      for {shadow_id, main_id} <- channel_map(shadow),
          source <- @sources,
          reduce: {0, 0, %{}} do
        {n, f, lacking} ->
          case fill(ctx, source, shadow_id, main_id) do
            {:ok, k, 0} ->
              {n + k, f, lacking}

            {:ok, k, skipped} ->
              {n + k, f, Map.update(lacking, main_id, skipped, &(&1 + skipped))}

            :failed ->
              {n, f + 1, lacking}
          end
      end

    skipped = lacking |> Map.values() |> Enum.sum()
    prev = last_backfill()

    if skipped > 0 and skipped != prev["skipped"],
      do:
        Logger.warning(
          "backfill: #{skipped} of the shadow's readings not copied, of streams we have no row for " <>
            "(by channel: #{inspect(lacking)}): they are copied once our collection records the stream"
        )

    shadow_status = record_shadow(shadow, last_backfill(prev, filled, failed, blocked, skipped))

    %{
      filled: filled,
      failed: failed,
      skipped: skipped,
      blocked: blocked,
      journal: journal_summary(journal),
      shadow_journal: shadow_status && shadow_status["journal"]
    }
  end

  defp journal_summary({:ok, stats}), do: stats
  defp journal_summary(:unavailable), do: :unavailable

  # The earliest time a write may still wait in another collector's
  # journal (a former leader replays its journal when it comes back), from
  # their heartbeats: what was pending at its last heartbeat, and anything
  # made since. A journal it couldn't ask blocks everything (its id is
  # returned with the bound). A collector unheard of for a day is taken as
  # gone, its journal with it.
  @gone_after "1 day"
  @blocked ~U[1970-01-01 00:00:00Z]
  defp other_journals do
    Repo.query!("""
    SELECT id, heartbeat_at, status->'journal' FROM collector_nodes
    WHERE id <> 'shadow' AND state <> 'shadow' AND heartbeat_at > now() - interval '#{@gone_after}'
    ORDER BY id
    """).rows
    |> Enum.map(fn
      [_id, at, %{"depth" => depth, "oldest_at" => oldest} = j]
      when depth > 0 and not is_map_key(j, "unavailable") ->
        {earliest([at, time(oldest)]), nil}

      [_id, at, %{"depth" => _} = j] when not is_map_key(j, "unavailable") ->
        {at, nil}

      [id, _at, _unknown] ->
        {@blocked, id}
    end)
    |> then(&{earliest(Enum.map(&1, fn {t, _} -> t end)), for({_, id} <- &1, id, do: id)})
  end

  defp time(iso) do
    case iso && DateTime.from_iso8601(iso) do
      {:ok, t, _} -> t
      _ -> @blocked
    end
  end

  defp earliest(times) do
    case Enum.reject(times, &is_nil/1) do
      [] -> nil
      times -> Enum.min(times, DateTime)
    end
  end

  # The shadow's channel ids mapped to ours, by Kick id; channels we don't
  # have (or removed) are left out.
  defp channel_map(shadow) do
    ours = Repo.query!("SELECT kick_user_id, id FROM channels").rows |> Map.new(&List.to_tuple/1)

    for [shadow_id, kick_user_id] <- shadow.("SELECT id, kick_user_id FROM channels", []),
        main_id = ours[kick_user_id],
        main_id != nil,
        do: {shadow_id, main_id}
  end

  # The shadow's working periods since the lookback (one longest cadence
  # before it), by {channel, source}.
  defp shadow_periods(shadow, lookback) do
    shadow.(
      "SELECT channel_id, source, from_at, to_at FROM coverage WHERE ok AND channel_id IS NOT NULL AND source = ANY($2) AND to_at IS NOT NULL AND to_at >= $1",
      [DateTime.add(lookback, -3600), @sources]
    )
    |> Enum.group_by(fn [c, s, _, _] -> {c, s} end, fn [_, _, a, b] -> {a, b} end)
  end

  # Our own working periods (never imported ones) since the lookback, and
  # the last one before it, so a hole crossing the lookback start keeps
  # its real start.
  defp native_periods(main_id, source, lookback) do
    Repo.query!(
      """
      SELECT from_at, to_at FROM coverage
      WHERE channel_id = $1 AND source = $2 AND ok AND collector IS NULL AND to_at >= $3
      UNION ALL
      (SELECT from_at, to_at FROM coverage
       WHERE channel_id = $1 AND source = $2 AND ok AND collector IS NULL AND to_at < $3
       ORDER BY to_at DESC LIMIT 1)
      """,
      [main_id, source, lookback]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  defp imported_periods(main_id, source, lookback) do
    Repo.query!(
      "SELECT from_at, to_at FROM coverage WHERE channel_id = $1 AND source = $2 AND collector = 'shadow' AND to_at >= $3",
      [main_id, source, DateTime.add(lookback, -3600)]
    ).rows
    |> Enum.map(&List.to_tuple/1)
  end

  # --- one channel and source ---------------------------------------------------

  # Plans from what we have now, reads the shadow (no local transaction
  # open meanwhile), then plans again and applies in one transaction: what
  # was ours by then stays ours. The rollup job for what it copied is
  # inserted in that transaction, so it exists exactly when the rows do.
  # Returns how many readings and periods were filled, and how many
  # readings were left out for want of their stream.
  defp fill(ctx, source, shadow_id, main_id) do
    theirs = Map.get(ctx.theirs, {shadow_id, source}, [])
    plan = fn -> plan(ctx, source, main_id, theirs) end

    case BackfillPlan.ranges(plan.()) do
      [] ->
        {:ok, 0, 0}

      ranges ->
        data = read(ctx.shadow, source, shadow_id, ranges)

        try do
          if source == "api", do: categories!(data.samples)

          {:ok, {n, skipped}} =
            Repo.transaction(fn ->
              plan = plan.()

              if BackfillPlan.ranges(plan) == [] do
                {0, 0}
              else
                done = apply_fill(source, main_id, plan, data, ctx)
                rollups!(main_id, hull(done.spans), done.streams)
                {done.filled, done.skipped}
              end
            end)

          {:ok, n, skipped}
        rescue
          error ->
            Logger.error(
              "backfill: #{source} of channel #{main_id} not filled: " <>
                Exception.format(:error, error, __STACKTRACE__)
            )

            :failed
        end
    end
  end

  defp plan(ctx, source, main_id, theirs) do
    BackfillPlan.plan(native_periods(main_id, source, ctx.lookback), theirs, Health.pad_s(source),
      from: ctx.lookback,
      now: ctx.now,
      settle_s: @settle_s,
      horizon: ctx.horizon,
      bound: ctx.bound
    )
  end

  # --- reading the shadow: one query a table, for all the ranges ----------------

  defp read(shadow, "api", shadow_id, ranges) do
    params = [shadow_id | unzip(ranges)]

    %{
      # With the cadence before each range: a reading there speaks for the
      # range's first seconds (`BackfillPlan.offline/4`), though it is
      # outside the range and never copied.
      samples:
        shadow.(
          """
          SELECT DISTINCT v.observed_at, v.viewers, v.category_id, s.started_at, c.name, c.first_seen_at
          FROM viewer_samples v
          JOIN streams s ON s.id = v.stream_id
          LEFT JOIN categories c ON c.id = v.category_id
          JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
            ON v.observed_at >= r.a - $4::bigint * interval '1 second' AND v.observed_at < r.b
          WHERE v.channel_id = $1
          """,
          params ++ [Health.pad_s("api")]
        ),
      # Only to tell where the shadow saw the channel offline: never copied.
      streams:
        shadow.(
          """
          SELECT DISTINCT s.started_at, s.ended_at FROM streams s
          JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
            ON s.started_at < r.b AND (s.ended_at IS NULL OR s.ended_at >= r.a)
          WHERE s.channel_id = $1
          """,
          params
        )
    }
  end

  defp read(shadow, "subscribers", shadow_id, ranges) do
    shadow.(
      """
      SELECT v.observed_at, v.active, v.active_gifted, v.canceled FROM subscriber_samples v
      JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
        ON v.observed_at >= r.a AND v.observed_at < r.b
      WHERE v.channel_id = $1
      """,
      [shadow_id | unzip(ranges)]
    )
  end

  defp read(shadow, "followers", shadow_id, ranges) do
    shadow.(
      """
      SELECT v.observed_at, v.followers FROM follower_samples v
      JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
        ON v.observed_at >= r.a AND v.observed_at < r.b
      WHERE v.channel_id = $1
      """,
      [shadow_id | unzip(ranges)]
    )
  end

  defp unzip(ranges), do: ranges |> Enum.unzip() |> Tuple.to_list()

  # --- applying, in the caller's transaction ------------------------------------
  # Each returns `%{filled:, skipped:, spans:, streams:}`: how many rows
  # and periods it filled, how many readings it left out for want of
  # their stream, and for the rollups the spans of what it copied and the
  # ids of the streams those rows are of.

  defp apply_fill("api", main_id, plan, data, ctx) do
    imported = imported_periods(main_id, "api", ctx.lookback)

    {copy, cover} =
      BackfillPlan.readings(
        plan,
        for([at, _, _, started_at | _] <- data.samples, do: {at, us(started_at)}),
        have("viewer_samples", main_id, plan),
        imported
      )

    # A reading goes into a stream we have, or nowhere: no stream is made here.
    ours = stream_ids(main_id, for([_, _, _, started_at | _] <- data.samples, do: started_at))

    stream_of =
      Map.new(data.samples, fn [at, _, _, started_at | _] -> {us(at), ours[us(started_at)]} end)

    {copy, lacking} = Enum.split_with(copy, &stream_of[us(&1)])
    cover = Enum.filter(cover, &stream_of[us(&1)])
    copied = MapSet.new(copy, &us/1)

    Stats.insert_samples(
      "viewer_samples",
      for(
        [at, viewers, category_id | _] <- data.samples,
        MapSet.member?(copied, us(at)),
        do: %{
          channel_id: main_id,
          observed_at: at,
          stream_id: stream_of[us(at)],
          viewers: viewers,
          category_id: category_id
        }
      )
    )

    offline =
      BackfillPlan.offline(
        plan,
        imported,
        for([a, b] <- data.streams, do: {a, b}),
        for([at | _] <- data.samples, do: at)
      )

    covered!(main_id, "api", Enum.map(cover, &{&1, &1}) ++ offline)

    %{
      filled: length(Enum.uniq(copy ++ cover)) + length(offline),
      skipped: length(lacking),
      # A reading changes the outlier flag of a neighbour within the
      # outlier window, and the weight (hours watched) of the next one
      # within the cap, which is shorter: whatever stream they are of.
      spans: for(at <- copy, do: {DateTime.add(at, -@reach_s), DateTime.add(at, @reach_s)}),
      streams: copy |> Enum.map(&stream_of[us(&1)]) |> Enum.uniq()
    }
  end

  defp apply_fill("subscribers", main_id, plan, rows, ctx) do
    {copy, cover} = decide(plan, rows, "subscriber_samples", main_id, ctx)

    Stats.insert_subscriber_samples(
      for(
        [at, active, gifted, canceled] <- rows,
        MapSet.member?(copy, us(at)),
        do: %{
          channel_id: main_id,
          observed_at: at,
          active: active,
          active_gifted: gifted,
          canceled: canceled
        }
      )
    )

    covered!(main_id, "subscribers", Enum.map(cover, &{&1, &1}))
    times = Enum.uniq(for([at | _] <- rows, MapSet.member?(copy, us(at)), do: at) ++ cover)
    # No rollup reads a subscriber reading.
    %{filled: length(times), skipped: 0, spans: [], streams: []}
  end

  defp apply_fill("followers", main_id, plan, rows, ctx) do
    {copy, cover} = decide(plan, rows, "follower_samples", main_id, ctx)
    rows = Enum.filter(rows, &MapSet.member?(copy, us(hd(&1))))

    Stats.insert_samples(
      "follower_samples",
      for(
        [at, followers] <- rows,
        do: %{channel_id: main_id, observed_at: at, followers: followers}
      )
    )

    covered!(main_id, "followers", Enum.map(cover, &{&1, &1}))

    %{
      filled: length(Enum.uniq(Enum.map(rows, &hd/1) ++ cover)),
      skipped: 0,
      # A stream's follower gain reads 30 minutes either side of it.
      spans: for([at, _] <- rows, do: {DateTime.add(at, -1800), DateTime.add(at, 1800)}),
      streams: []
    }
  end

  # Our streams among those starting at `starts`: their ids, by start.
  defp stream_ids(main_id, starts) do
    case starts |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        %{}

      starts ->
        Repo.query!(
          "SELECT started_at, id FROM streams WHERE channel_id = $1 AND started_at = ANY($2)",
          [main_id, starts]
        ).rows
        |> Map.new(fn [started_at, id] -> {us(started_at), id} end)
    end
  end

  # The categories the shadow's readings name, where we lack them, before
  # the transaction and each in a statement of its own, in id order: none
  # is held while another is waited for, whatever order the Writer upserts
  # them in. One we have is left as it is.
  defp categories!(samples) do
    rows =
      for [_, _, id, _, name, first_seen_at] <- samples,
          id != nil and name != nil,
          do: %{id: id, name: name, first_seen_at: first_seen_at, updated_at: first_seen_at}

    for row <- rows |> Enum.uniq_by(& &1.id) |> Enum.sort_by(& &1.id),
        do: Repo.insert_all("categories", [row], on_conflict: :nothing)
  end

  defp decide(plan, rows, table, main_id, ctx) do
    {copy, cover} =
      BackfillPlan.readings(
        plan,
        Enum.map(rows, &hd/1),
        have(table, main_id, plan),
        imported_periods(main_id, plan_source(table), ctx.lookback)
      )

    {MapSet.new(copy, &us/1), cover}
  end

  defp plan_source("subscriber_samples"), do: "subscribers"
  defp plan_source("follower_samples"), do: "followers"

  # The reading times we have in the plan's ranges (ours or imported), and
  # half a cadence around them (`BackfillPlan.readings/4`); viewers with
  # their stream's start.
  # sobelow_skip ["SQL.Query"]
  defp have("viewer_samples", main_id, plan) do
    Repo.query!(
      """
      SELECT v.observed_at, s.started_at FROM viewer_samples v
      JOIN streams s ON s.id = v.stream_id
      JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
        ON v.observed_at >= r.a - $4::bigint * interval '1 microsecond'
       AND v.observed_at < r.b + $4::bigint * interval '1 microsecond'
      WHERE v.channel_id = $1
      """,
      [main_id | unzip(BackfillPlan.ranges(plan))] ++ [div(plan.pad, 2)]
    ).rows
    |> Enum.map(fn [at, started_at] -> {at, us(started_at)} end)
  end

  # `table` is only ever one of the two literals in `decide/5`'s callers.
  # sobelow_skip ["SQL.Query"]
  defp have(table, main_id, plan) do
    pad = div(plan.pad, 2)

    Repo.query!(
      """
      SELECT v.observed_at FROM #{table} v
      JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
        ON v.observed_at >= r.a - $4::bigint * interval '1 microsecond'
       AND v.observed_at < r.b + $4::bigint * interval '1 microsecond'
      WHERE v.channel_id = $1
      """,
      [main_id | unzip(BackfillPlan.ranges(plan))] ++ [pad]
    ).rows
    |> List.flatten()
    |> Enum.uniq()
  end

  defp covered!(main_id, source, periods) do
    rows =
      for {from, to} <- periods do
        %{
          channel_id: main_id,
          source: source,
          from_at: from,
          to_at: to,
          ok: true,
          collector: "shadow"
        }
      end

    # At most 65 535 parameters a statement.
    for chunk <- Enum.chunk_every(rows, 5_000), do: Repo.insert_all("coverage", chunk)
  end

  # The rollup job of one piece, in its transaction: this channel's hours
  # over what was copied, and the streams those rows are of (their figures,
  # whole: a copied reading may lie past its stream's end as we have it).
  defp rollups!(_main_id, nil, _streams), do: :ok

  defp rollups!(main_id, {from, to}, streams) do
    %{
      "kind" => "rollups",
      "channel_id" => main_id,
      "from" => DateTime.to_iso8601(from),
      "to" => DateTime.to_iso8601(to),
      "stream_ids" => streams
    }
    |> Reprocess.new(queue: @rollup_queue, max_attempts: @rollup_attempts)
    |> Oban.insert!()
  end

  # A job whose node died under it stays "executing": Oban's Lifeline isn't
  # run here (not every worker has a timeout to tell a dead job from a slow
  # one). `Reprocess` has one, so a job of our queue still executing an
  # hour past it isn't running, and is made available again, with an
  # attempt left if that was its last. Oban's timestamps are UTC without a
  # zone.
  defp requeue_orphans! do
    dead_ms = Reprocess.timeout(nil) + :timer.hours(1)
    before = DateTime.utc_now() |> DateTime.add(-dead_ms, :millisecond) |> DateTime.to_naive()

    %{num_rows: n} =
      Repo.query!(
        """
        UPDATE oban_jobs
        SET state = 'available', max_attempts = GREATEST(max_attempts, attempt + 1)
        WHERE state = 'executing' AND queue = $1 AND attempted_at < $2
        """,
        [to_string(@rollup_queue), before]
      )

    if n > 0, do: Logger.warning("backfill: #{n} rollup job(s) left executing, queued again")
  end

  defp hull(spans) do
    case Enum.reject(spans, &is_nil/1) do
      [] ->
        nil

      spans ->
        {spans |> Enum.map(&elem(&1, 0)) |> Enum.min(DateTime),
         spans |> Enum.map(&elem(&1, 1)) |> Enum.max(DateTime)}
    end
  end

  defp us(%DateTime{} = t), do: DateTime.to_unix(t, :microsecond)

  # The shadow's leading collector, as our row "shadow": stale when the
  # shadow stops collecting or can't be reached. Returns its status.
  defp record_shadow(shadow, last_backfill) do
    case shadow.(
           "SELECT id, epoch, heartbeat_at, status FROM collector_nodes WHERE state = 'leader' ORDER BY heartbeat_at DESC LIMIT 1",
           []
         ) do
      [[id, epoch, heartbeat_at, status]] ->
        Repo.query!(
          """
          INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status)
          VALUES ('shadow', 'shadow', $1, $2, $2, $3)
          ON CONFLICT (id) DO UPDATE SET epoch = EXCLUDED.epoch, heartbeat_at = EXCLUDED.heartbeat_at, status = EXCLUDED.status
          """,
          [
            epoch,
            heartbeat_at,
            Map.merge(status || %{}, %{"shadow_collector" => id, "last_backfill" => last_backfill})
          ]
        )

        status

      [] ->
        nil
    end
  end

  # The last pass's outcome, as kept on the shadow's row.
  defp last_backfill do
    case Repo.query!("SELECT status->'last_backfill' FROM collector_nodes WHERE id = 'shadow'").rows do
      [[%{} = prev]] -> prev
      _ -> %{}
    end
  end

  # What the alerts read (`Alerts.Rules`): failed passes in a row and since
  # when, and since when a journal has held passes back. A blocked pass
  # neither clears nor adds to the failures.
  defp last_backfill(prev, filled, failed, blocked, skipped) do
    now = DateTime.utc_now()

    {failed_passes, failing_since} =
      cond do
        failed > 0 -> {(prev["failed_passes"] || 0) + 1, prev["failing_since"] || now}
        blocked != [] -> {prev["failed_passes"] || 0, prev["failing_since"]}
        true -> {0, nil}
      end

    %{
      "at" => now,
      "filled" => filled,
      "failed" => failed,
      "skipped" => skipped,
      "failed_passes" => failed_passes,
      "failing_since" => failing_since,
      "blocked" => blocked,
      "blocked_since" => if(blocked != [], do: prev["blocked_since"] || now)
    }
  end
end
