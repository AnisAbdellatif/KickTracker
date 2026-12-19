defmodule KickTracker.Workers.Backfill do
  @moduledoc """
  Fills our gaps from the shadow collector (project.md §10.5), every 5
  minutes on the collecting node, when `SHADOW_DATABASE_URL` is set.

  For each channel and source (`api`, `subscribers`, `followers`, `chat`)
  over the last `BACKFILL_DAYS`, `Collector.BackfillPlan` finds our holes
  (from our own coverage only) inside what the shadow vouches for and
  settled on both sides, and decides which of the shadow's readings and
  chat minutes to copy. They are inserted here on their natural keys, so
  a row we have always wins. Every read of a pass is of one snapshot of
  the shadow's database (`Remote.snapshot/2`; a pass asks its connection's
  isolation level first, and doesn't run at read committed), so a minute's
  totals and its chatters are of the same moment; a connection lost on the
  way is not replaced, and the read that finds it gone ends the pass.

  **Streams are our collection's alone.** The pass never inserts, ends,
  reopens or otherwise writes a `streams` or `stream_changes` row, and
  never goes through `Collector.Ops` (whose reading and chat operations
  record the stream they name): the channel's process holds each stream's
  state in memory, and a second writer behind its back can't be kept in
  step with it. A viewer reading is copied only into a stream we already
  have (the same `started_at`, Kick's own); one of a stream we lack is
  left out, with no coverage, so it stays a hole and is looked at again
  every pass of the lookback, and copied once our collection has recorded
  the stream (from Kick's events, or seeing it live). A chat minute the
  shadow counts in a stream we lack waits the same way; one it counts in
  no stream is copied with none. What waits is counted (`skipped`) and
  logged when the number changes. So a mistake here can leave a hole,
  never a stream that isn't one or a live channel that isn't live.

  Settled means no collector may still write there: before our journal's
  oldest pending write, and before the earliest time another collector's
  journal may hold one (from the `collector_nodes` heartbeats: what was
  pending at its last heartbeat, or else the heartbeat itself). A journal
  that couldn't be asked holds everything back; with our own unknown, chat
  waits (a replayed minute would count twice) and the polls fill closed
  holes only. A collector unheard of for a day (`@gone_after`) no longer
  holds anything back: its journal is taken as lost, and replaying it
  after all would double the chat minutes copied meanwhile. One never seen
  (no row) can't be counted at all.

  Coverage recorded here (`collector = 'shadow'`) vouches only for what
  was copied with it, in the same transaction: one polled reading at `t`
  is `from_at = to_at = t`, one chat minute (copied, or observed silence)
  is `from_at = to_at = minute`, consecutive minutes joined. Where the
  shadow saw the channel offline, the API's settled holes are recorded
  too: working polls, no stream of the shadow's (whether we have it or
  not) and no reading of its within a cadence before, so the cadence
  after a reading left out for want of its stream stays a hole with it. A
  category the shadow's readings name and we lack is inserted before the
  transaction, each in a statement of its own, and one we have is never
  rewritten. A second pass over the same input copies, records, rewrites
  and queues nothing.

  **A chat minute is copied whole, where we have nothing of it, or not at
  all.** Our own writer recounts a minute from its chatters' rows, so the
  two never write one channel's minutes at once: the piece takes the
  privacy lock, then the channel's chat lock (`Stats.lock_chat!/1`, which
  our writer takes for every channel of a batch before it writes a row),
  and only then plans, so a deletion, an import or a minute of our own
  committed meanwhile is in the plan. The minute takes the shadow's totals
  (its chatters removed here left out of the per-user rows, as a deletion
  leaves ours), and is inserted, never added to: with any of its rows
  there after all, the piece fails and rolls back. A minute whose
  chatters' rows on the shadow don't add up to its totals (fewer rows only
  where chatters were removed there) isn't copied, stays a hole, and is
  logged. Chatters are read only for the minutes a piece can copy (none
  of ours, in a stream we have or in none), and for `@chat_rows` rows of
  them at most (a minute at least), oldest first: the rest of a longer
  hole stays a hole, and is the next passes'.

  Each channel and source is applied in a transaction of its own, which
  takes row locks only on what it inserts or adds to (a chatter's total
  in a stream, a user's name), and the key-share locks of its foreign
  keys, which wait for no write our collection makes; one failing is
  logged as an error and rolled back, and the others go on. While a chat
  piece runs, a batch of our writer's with a minute of that channel waits
  for it, with no row locked: about two seconds for a piece of the full
  `@chat_rows`. A piece has no time limit of its own (a transaction's
  doesn't count inside the connection the pass keeps); the pass's ten
  minutes are the only one, for its reads and its writes alike.
  The rollup job for what a piece copied is inserted in that same
  transaction: it exists if and only if the rows do, whatever fails or
  dies afterwards. It names its channel (only that channel's hours are
  rebuilt), the span of what was copied (a viewer reading and the
  outlier window either side of it, where a neighbour's flag or weight
  can change; a follower reading thirty minutes either side; a chat
  minute itself), and every stream a copied reading or minute is of,
  whose statistics are rebuilt whole (computations of one stream take
  turns, `Rollups.stream_stats/1`: the job that read first can't write
  over a later one). Subscriber readings feed no rollup. The jobs wait in
  a queue of their own, `backfill`: a build from before they named their
  channel would rebuild every channel for each of them, and doesn't run
  that queue, so after a rollback they wait for a build that does. The
  job is tried `@rollup_attempts` times, each wait about twice the last,
  over some twelve days; one that fails them all is Oban's to show, and
  `mix kick_tracker.rebuild` the remedy. One its node died under would
  stay "executing" for good, as nothing here rescues Oban's orphans:
  each run of this worker makes those of this queue available again, an
  hour past the time `Workers.Reprocess` allows a job.

  Failures are counted in the pass's summary (`failed`) and kept on the
  shadow's row (`failed_passes` in a row and `failing_since`, until a pass
  fails nothing); the alerts raise three failed passes in a row. A pass
  held back by a journal it couldn't ask says so (`blocked`, the
  collectors', `"self"` for ours), and keeps the failure count as it was;
  the alerts raise being held back for a day (`blocked_since`). A read of
  the shadow that fails ends the pass (ten minutes for all of them, one
  for each); what was committed before it stays, with its rollup jobs.

  Only what the shadow observes is filled: viewers (from polls),
  subscriber and follower totals, chat. Streams, their ends and their
  title and category changes are never taken from it. Webhook events are
  the receivers' (a backup receiver spools them, §15.2). Removed channels
  and users stay removed. The shadow's own state, as of the pass's
  start, is recorded as the `collector_nodes` row `shadow`, for the
  health page and the alerts.
  """

  use Oban.Worker, queue: :kick, max_attempts: 1, unique: [period: 240]

  require Logger

  alias KickTracker.{Collector, Health, KickUsers, Metrics, Privacy, Repo, Stats}
  alias KickTracker.Collector.{BackfillPlan, Journal, Remote}
  alias KickTracker.Workers.Reprocess

  # How long each source's latest writes are left to the collectors (ours
  # and the shadow's) before they count as final, in seconds.
  @settle_s %{"api" => 120, "subscribers" => 120, "followers" => 120, "chat" => 240}
  # One pass at a time, across nodes (advisory lock class, key).
  @lock {4243, 1}
  # Oban's usual maximum: with its backoff (15 + 2^attempt seconds), the
  # last attempt comes twelve days after the first.
  @rollup_attempts 20
  # The rollup jobs' own queue. Not `kick`: `Workers.Reprocess` as it was
  # before these jobs named their channel would rebuild every channel for
  # each of them, and a build that old doesn't run this queue.
  @rollup_queue :backfill
  # How many chatters' rows a chat piece copies at most (a minute at
  # least), oldest first; the rest is the next passes'. It bounds what a
  # piece holds in memory and how long it holds the channel's chat lock,
  # which our writer waits for (a few seconds at this size).
  @chat_rows 200_000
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
  # snapshot. Options (test seams): `now:`, `chat_rows:` (`@chat_rows`),
  # and `journal:`, a function answering like `Journal.pending/0`. The
  # ten minutes are the whole pass's: nothing run on this connection can
  # have a time limit of its own. Returns `%{filled: n, ...}`;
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
      bound: elem(others, 0),
      chat_rows: Keyword.get(opts, :chat_rows, @chat_rows)
    }

    # Collectors whose journal is unknown: what they hold back waits.
    blocked = if(journal == :unavailable, do: ["self"], else: []) ++ elem(others, 1)

    ctx = Map.put(ctx, :theirs, shadow_periods(shadow, ctx.lookback))

    {filled, failed, lacking} =
      for {shadow_id, main_id} <- channel_map(shadow),
          source <- ["api", "subscribers", "followers", "chat"],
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
          "backfill: #{skipped} of the shadow's readings and chat minutes not copied, of streams we have no row for " <>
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

  # Chat adds up, so a write replayed over a copied minute counts twice:
  # with our own journal unknown, the period closing a hole may be another
  # collector's, and nothing says ours is empty.
  defp bound(%{horizon: :unavailable}, "chat"), do: @blocked
  defp bound(ctx, _source), do: ctx.bound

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
      "SELECT channel_id, source, from_at, to_at FROM coverage WHERE ok AND channel_id IS NOT NULL AND to_at IS NOT NULL AND to_at >= $1",
      [DateTime.add(lookback, -3600)]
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

  defp removed_users do
    Repo.query!("SELECT kick_user_id FROM removals WHERE kind = 'user'").rows
    |> List.flatten()
    |> MapSet.new()
  end

  # --- one channel and source ---------------------------------------------------

  # Plans from what we have now, reads the shadow (no local transaction
  # open meanwhile), then plans again and applies in one transaction: what
  # was ours by then stays ours. The rollup job for what it copied is
  # inserted in that transaction, so it exists exactly when the rows do.
  # Returns how many readings, minutes and periods were filled, and how
  # many readings and minutes were left out for want of their stream.
  defp fill(ctx, source, shadow_id, main_id) do
    theirs = Map.get(ctx.theirs, {shadow_id, source}, [])
    plan = fn -> plan(ctx, source, main_id, theirs) end

    case BackfillPlan.ranges(plan.()) do
      [] ->
        {:ok, 0, 0}

      ranges ->
        data = read(ctx, source, shadow_id, main_id, ranges)

        try do
          if source == "api", do: categories!(data.samples)

          {:ok, {n, skipped}} =
            Repo.transaction(fn ->
              # Chat: whatever a deletion, an import or our own writer
              # commits while we wait for the locks is in the plan, and
              # none of them writes the channel's minutes until we commit.
              if source == "chat" do
                Privacy.lock!()
                Stats.lock_chat!(main_id)
              end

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
      settle_s: @settle_s[source],
      horizon: ctx.horizon,
      bound: bound(ctx, source)
    )
  end

  # --- reading the shadow: one query a table, for all the ranges ----------------

  defp read(%{shadow: shadow}, "api", shadow_id, _main_id, ranges) do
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

  defp read(ctx, "subscribers", shadow_id, _main_id, ranges) do
    ctx.shadow.(
      """
      SELECT v.observed_at, v.active, v.active_gifted, v.canceled FROM subscriber_samples v
      JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
        ON v.observed_at >= r.a AND v.observed_at < r.b
      WHERE v.channel_id = $1
      """,
      [shadow_id | unzip(ranges)]
    )
  end

  defp read(ctx, "followers", shadow_id, _main_id, ranges) do
    ctx.shadow.(
      """
      SELECT v.observed_at, v.followers FROM follower_samples v
      JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
        ON v.observed_at >= r.a AND v.observed_at < r.b
      WHERE v.channel_id = $1
      """,
      [shadow_id | unzip(ranges)]
    )
  end

  # The shadow's whole-minute rows in the ranges, and the chatters (with
  # their names) of those that can be copied now: ones we have no row for,
  # in a stream we have or in none, oldest first up to the piece's size.
  # A minute whose chatters aren't read here isn't copied by this pass.
  # shortcut: minutes whose rows don't add up are read again every pass,
  # and a piece's size of them would hold back the minutes after them;
  # set them aside when the "don't add up" warning shows that many.
  defp read(%{shadow: shadow} = ctx, "chat", shadow_id, main_id, ranges) do
    minutes =
      shadow.(
        """
        SELECT m.minute, m.messages, m.chatters, s.started_at FROM chat_minutes m
        LEFT JOIN streams s ON s.id = m.stream_id
        JOIN unnest($2::timestamptz[], $3::timestamptz[]) r(a, b)
          ON m.minute >= r.a AND m.minute + interval '1 minute' <= r.b
        WHERE m.channel_id = $1
        """,
        [shadow_id | unzip(ranges)]
      )

    local = local_minutes(main_id, Enum.map(minutes, &hd/1))
    ours = stream_ids(main_id, for([_, _, _, started_at] <- minutes, do: started_at))

    {wanted, _rows} =
      minutes
      |> Enum.filter(fn [m, _, _, started_at] ->
        not Map.has_key?(local, us(m)) and (started_at == nil or ours[us(started_at)] != nil)
      end)
      |> Enum.sort_by(&us(hd(&1)))
      |> Enum.reduce_while({[], 0}, fn [m, _, chatters, _], {wanted, rows} ->
        if wanted == [] or rows + chatters <= ctx.chat_rows,
          do: {:cont, {[m | wanted], rows + chatters}},
          else: {:halt, {wanted, rows}}
      end)

    chatters =
      if wanted == [],
        do: [],
        else:
          shadow.(
            """
            SELECT u.minute, u.user_id, u.messages, k.username, k.seen_at
            FROM chat_minute_users u LEFT JOIN kick_users k ON k.id = u.user_id
            WHERE u.channel_id = $1 AND u.minute = ANY($2)
            """,
            [shadow_id, wanted]
          )

    %{
      minutes:
        Map.new(minutes, fn [m, messages, chatters, started_at] ->
          {us(m), {m, messages, chatters, started_at}}
        end),
      # Every minute asked for has an entry, empty with no rows.
      chatters: Map.merge(Map.new(wanted, &{us(&1), []}), Enum.group_by(chatters, &us(hd(&1))))
    }
  end

  defp unzip(ranges), do: ranges |> Enum.unzip() |> Tuple.to_list()

  # Our chat minutes among `minutes`, by microsecond, with their message
  # count (-1 for a minute with chatters and no total: never equal).
  defp local_minutes(main_id, minutes) do
    Repo.query!(
      """
      SELECT minute, coalesce(max(messages), -1) FROM (
        SELECT minute, messages FROM chat_minutes WHERE channel_id = $1 AND minute = ANY($2)
        UNION ALL
        SELECT minute, NULL FROM chat_minute_users WHERE channel_id = $1 AND minute = ANY($2)
      ) x GROUP BY minute
      """,
      [main_id, minutes]
    ).rows
    |> Map.new(fn [m, n] -> {us(m), n} end)
  end

  # --- applying, in the caller's transaction ------------------------------------
  # Each returns `%{filled:, skipped:, spans:, streams:}`: how many rows
  # and periods it filled, how many readings or minutes it left out for
  # want of their stream, and for the rollups the spans of what it copied
  # and the ids of the streams those rows are of.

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

  defp apply_fill("chat", main_id, plan, data, ctx) do
    # A user removed meanwhile stays removed: no deletion runs until we
    # commit (`fill/4` took the lock).
    removed = removed_users()
    candidates = BackfillPlan.minutes(plan)
    local = local_minutes(main_id, candidates)

    # A minute joins the stream the shadow counts it in, or waits for us
    # to have that stream, as a reading does: chat never makes one.
    ours = stream_ids(main_id, for({_, {_, _, _, started_at}} <- data.minutes, do: started_at))

    lacking =
      for {k, {_, _, _, started_at}} <- data.minutes,
          started_at != nil and ours[us(started_at)] == nil,
          into: MapSet.new(),
          do: k

    {waiting, minutes} = Enum.split_with(candidates, &MapSet.member?(lacking, us(&1)))

    # A minute is copied whole or not at all. One whose chatters weren't
    # read (past this piece's size, or not to be copied when the shadow
    # was read) is left to a later pass, and one whose rows don't add up
    # to its totals stays a hole: neither is copied or recorded.
    theirs = fn m ->
      k = us(m)
      if not is_map_key(local, k), do: data.minutes[k]
    end

    minutes = Enum.reject(minutes, &(theirs.(&1) != nil and data.chatters[us(&1)] == nil))

    {torn, minutes} =
      Enum.split_with(minutes, fn m ->
        case theirs.(m) do
          {_, messages, chatters, _} -> not whole?(messages, chatters, data.chatters[us(m)])
          nil -> false
        end
      end)

    if torn != [],
      do:
        Logger.warning(
          "backfill: #{length(torn)} chat minute(s) of channel #{main_id} not copied: " <>
            "the shadow's rows of their chatters don't add up to their totals"
        )

    shadow = for {_, {m, messages, _, _}} <- data.minutes, into: %{}, do: {m, messages}

    {copy, runs} =
      BackfillPlan.chat(
        minutes,
        shadow,
        Map.new(local, fn {k, n} -> {DateTime.from_unix!(k, :microsecond), n} end),
        imported_periods(main_id, "chat", ctx.lookback)
      )

    # A minute's totals are copied as the shadow counted them; its removed
    # chatters stay out, as a deletion leaves our own minutes (§12.7).
    copied =
      for m <- copy do
        {_, messages, chatters, started_at} = data.minutes[us(m)]

        users =
          for [_, id | _] = u <- Map.get(data.chatters, us(m), []),
              not MapSet.member?(removed, id),
              do: u

        %{
          minute: m,
          stream_id: started_at && ours[us(started_at)],
          messages: messages,
          chatters: chatters,
          users:
            Map.new(users, fn [_, id, n | _] ->
              {id, %{messages: n, first_at: m, last_at: DateTime.add(m, 59)}}
            end),
          names: for([_, id, _, name, seen_at] <- users, name != nil, do: {id, name, seen_at})
        }
      end

    Stats.insert_chat(main_id, copied)
    KickUsers.upsert(Enum.flat_map(copied, & &1.names))
    covered!(main_id, "chat", runs)

    %{
      filled: length(copy) + length(runs),
      skipped: Enum.count(waiting, &(not Map.has_key?(local, us(&1)))),
      spans: for(m <- copy, do: {m, DateTime.add(m, 60)}),
      streams: for(%{stream_id: id} <- copied, id != nil, uniq: true, do: id)
    }
  end

  # A minute's rows on the shadow against its totals: one row a chatter,
  # or fewer where chatters were removed there, whose messages (one each
  # at least) the totals still count.
  defp whole?(messages, chatters, users) do
    gone = chatters - length(users)
    sum = Enum.sum_by(users, fn [_, _, n | _] -> n end)
    if gone == 0, do: sum == messages, else: gone > 0 and sum + gone <= messages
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
