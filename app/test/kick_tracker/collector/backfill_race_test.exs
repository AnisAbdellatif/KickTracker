defmodule KickTracker.Collector.BackfillRaceTest do
  @moduledoc """
  A `Workers.Backfill` pass, our own collection and the rollup jobs
  writing at the same moment, on real connections outside the test
  sandbox, so the row and advisory locks are really contended. Everything
  written is deleted after.
  """

  use ExUnit.Case, async: false
  @moduletag :capture_log

  import KickTracker.Fixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias KickTracker.Collector.{Ops, Remote}
  alias KickTracker.{OtherSide, Repo, Rollups}
  alias KickTracker.Workers.{Backfill, Reprocess}

  @base ~U[2026-12-01 23:00:00.000000Z]
  @kick_id 7_100_003
  @category 88_774_113
  @empty {:ok, %{depth: 0, oldest_at: nil, buried: 0}}

  defp at(s), do: DateTime.add(@base, s)
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp pass(now) do
    {:ok, summary} =
      Remote.snapshot(
        OtherSide.url(),
        &Backfill.run(&1, now: at(now), journal: fn -> @empty end)
      )

    summary
  end

  setup do
    OtherSide.reset!()

    [[sc]] =
      OtherSide.query!(
        "INSERT INTO channels (kick_user_id, slug, timezone, tracked_since, active, public, inserted_at, updated_at) VALUES ($1, 'somestreamer', 'Etc/UTC', now(), true, true, now(), now()) RETURNING id",
        [@kick_id]
      )

    c =
      unboxed(fn ->
        c = channel!(kick_user_id: @kick_id)
        # The week's chunk, as live collection has already made it: making
        # it locks `streams`, which these tests hold.
        samples!(c, stream!(c, at(0)), [{at(0), 1}])

        for t <- ~w(viewer_samples streams),
            do: Repo.query!("DELETE FROM #{t} WHERE channel_id = $1", [c.id])

        c
      end)

    on_exit(fn ->
      unboxed(fn ->
        for table <-
              ~w(hourly_stats stream_stats viewer_flags follower_samples viewer_samples
                 coverage streams),
            do: Repo.query!("DELETE FROM #{table} WHERE channel_id = $1", [c.id])

        Repo.query!("DELETE FROM channels WHERE id = $1", [c.id])
        Repo.query!("DELETE FROM categories WHERE id = $1", [@category])
        Repo.query!("DELETE FROM collector_nodes WHERE id = 'shadow'")
        Repo.query!("DELETE FROM oban_jobs WHERE worker = 'KickTracker.Workers.Reprocess'")
      end)
    end)

    %{c: c, sc: sc}
  end

  # The query `backend` blocks, once it does.
  defp blocked_by(backend, tries \\ 250)
  defp blocked_by(_, 0), do: flunk("nothing waited")

  defp blocked_by(backend, tries) do
    case Repo.query!(
           "SELECT query FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid))",
           [backend]
         ).rows do
      [] -> Process.sleep(10) && blocked_by(backend, tries - 1)
      [[sql] | _] -> sql
    end
  end

  # The shadow's stream from -1200 with a reading a minute from 120 to
  # `last`, each naming `@category`; ours has the stream and none of them.
  defp outage!(c, sc, last) do
    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(-1200)]
      )

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'api', $2, $3, true)",
      [sc, at(120), at(last)]
    )

    OtherSide.query!(
      "INSERT INTO categories (id, name, first_seen_at, updated_at) VALUES ($1, 'somecategory', $2, $2)",
      [@category, at(120)]
    )

    for s <- 120..last//60 do
      OtherSide.query!(
        "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers, category_id) VALUES ($1, $2, $3, 30, $4)",
        [sc, at(s), ss, @category]
      )
    end

    unboxed(fn -> stream!(c, at(-1200)) end)
  end

  defp stream_row(c) do
    Repo.query!("SELECT ended_at, end_source FROM streams WHERE channel_id = $1", [c.id]).rows
  end

  test "a pass and our poll after an outage, both writing the category: the pass waits holding nothing",
       %{c: c, sc: sc} do
    outage!(c, sc, 720)
    parent = self()

    # Ours, back: in one transaction of the writer, the category, then the
    # reading, then the stream's end.
    poll =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Ops.apply!({:category, %{id: @category, name: "somecategory"}, at(900)})
            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:poll, backend})
            receive do: (:go -> :ok)
            Ops.apply!({:viewer_sample, c.id, at(-1200), at(900), 300, @category})
            Ops.apply!({:stream, c.id, {:close, at(-1200), at(900), :poll}})
            send(parent, :written)
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:poll, backend}, 5000
    backfill = Task.async(fn -> unboxed(fn -> pass(1200) end) end)
    assert unboxed(fn -> blocked_by(backend) end) =~ "categories"
    # While the pass waits, our writes to the stream go through: it holds
    # no lock they need, so there is no cycle to break.
    send(poll.pid, :go)
    assert_receive :written, 5000
    assert Task.yield(backfill, 200) == nil
    send(poll.pid, :commit)
    assert {:ok, :ok} = Task.await(poll)
    assert %{failed: 0, filled: 11} = Task.await(backfill)

    unboxed(fn ->
      assert stream_row(c) == [[at(900), "poll"]]

      assert Repo.query!(
               "SELECT count(*), count(DISTINCT stream_id) FROM viewer_samples WHERE channel_id = $1",
               [c.id]
             ).rows ==
               [[12, 1]]

      assert Repo.query!("SELECT name FROM categories WHERE id = $1", [@category]).rows ==
               [["somecategory"]]
    end)
  end

  test "a pass copies into a stream our collection is ending, without waiting for it", %{
    c: c,
    sc: sc
  } do
    outage!(c, sc, 720)
    parent = self()

    # The writer's transaction, ending the stream, not yet committed.
    close =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Ops.apply!({:stream, c.id, {:close, at(-1200), at(60), :poll}})
            send(parent, :closing)
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive :closing, 5000
    # The whole pass, while the stream's row is locked for that update.
    assert %{failed: 0, filled: 11} =
             Task.await(Task.async(fn -> unboxed(fn -> pass(1200) end) end), 10_000)

    unboxed(fn -> assert stream_row(c) == [[nil, nil]] end)
    send(close.pid, :commit)
    assert {:ok, :ok} = Task.await(close)

    unboxed(fn ->
      # The end is our collection's, as it wrote it.
      assert stream_row(c) == [[at(60), "poll"]]
      assert %{failed: 0, filled: 0} = pass(1500)
      assert stream_row(c) == [[at(60), "poll"]]
    end)
  end

  test "a pass killed while a piece waits: what it committed stays with its job, the rest is rolled back",
       %{c: c, sc: sc} do
    outage!(c, sc, 720)

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'followers', $2, $2, true)",
      [sc, at(120)]
    )

    OtherSide.query!(
      "INSERT INTO follower_samples (channel_id, observed_at, followers) VALUES ($1, $2, 1000)",
      [sc, at(120)]
    )

    parent = self()

    # Our own writer, holding the row of that moment's reading: its own count.
    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Ops.apply!({:follower_sample, c.id, at(120), 1001})
            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:holding, backend})
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:holding, backend}, 5000
    {:ok, backfill} = Task.start(fn -> unboxed(fn -> pass(1200) end) end)
    assert unboxed(fn -> blocked_by(backend) end) =~ "follower_samples"

    [[waiting]] =
      unboxed(fn ->
        Repo.query!("SELECT pid FROM pg_stat_activity WHERE $1 = ANY(pg_blocking_pids(pid))", [
          backend
        ]).rows
      end)

    # The node dies mid-pass.
    Process.exit(backfill, :kill)

    gone = fn gone, tries ->
      case unboxed(fn ->
             Repo.query!("SELECT 1 FROM pg_stat_activity WHERE pid = $1 AND state <> 'idle'", [
               waiting
             ]).rows
           end) do
        [] -> :ok
        _ when tries > 0 -> Process.sleep(20) && gone.(gone, tries - 1)
        _ -> flunk("the killed pass still holds its connection")
      end
    end

    gone.(gone, 250)
    send(holder.pid, :commit)
    assert {:ok, :ok} = Task.await(holder)

    shadow_periods = fn source ->
      Repo.query!(
        "SELECT count(*) FROM coverage WHERE channel_id = $1 AND source = $2 AND collector = 'shadow'",
        [c.id, source]
      ).rows
    end

    jobs = fn ->
      Repo.query!("SELECT args FROM oban_jobs WHERE worker = $1", [inspect(Reprocess)]).rows
    end

    unboxed(fn ->
      # The viewer readings' piece was committed, with its coverage and its job.
      assert Repo.query!("SELECT count(*) FROM viewer_samples WHERE channel_id = $1", [c.id]).rows ==
               [[11]]

      assert shadow_periods.("api") == [[11]]
      assert [[%{"channel_id" => channel_id}]] = jobs.()
      assert channel_id == c.id
      # The followers' piece was not: the reading there is ours, with no period of the shadow's.
      assert Repo.query!("SELECT followers FROM follower_samples WHERE channel_id = $1", [c.id]).rows ==
               [[1001]]

      assert shadow_periods.("followers") == [[0]]

      # Its lock went with its connection: the next pass runs, and finishes the job.
      assert %{failed: 0, filled: 1} = summary = pass(1500)
      refute Map.has_key?(summary, :locked)

      # Our reading stays as we wrote it, and is vouched for; it changed
      # nothing a rollup reads, so no second job.
      assert Repo.query!("SELECT followers FROM follower_samples WHERE channel_id = $1", [c.id]).rows ==
               [[1001]]

      assert shadow_periods.("followers") == [[1]]
      assert length(jobs.()) == 1
    end)
  end

  test "categories of readings in two holes, which our writer records in the other order: neither waits for the other in a circle",
       %{c: c, sc: sc} do
    unboxed(fn ->
      stream!(c, at(-1200), at(510))
      for x <- [0, 240, 480], do: covered!(c, "api", at(x), at(x))
    end)

    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(-1200)]
      )

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'api', $2, $3, true)",
      [sc, at(0), at(600)]
    )

    for {t, category} <- [{120, @category}, {360, @category + 1}] do
      OtherSide.query!(
        "INSERT INTO categories (id, name, first_seen_at, updated_at) VALUES ($1, 'somecategory', $2, $2)",
        [category, at(t)]
      )

      OtherSide.query!(
        "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers, category_id) VALUES ($1, $2, $3, 500, $4)",
        [sc, at(t), ss, category]
      )
    end

    on_exit(fn ->
      unboxed(fn -> Repo.query!("DELETE FROM categories WHERE id = $1", [@category + 1]) end)
    end)

    parent = self()

    # The pass, held once it has read the shadow's readings and categories.
    backfill =
      Task.async(fn ->
        unboxed(fn ->
          Remote.snapshot(OtherSide.url(), fn q ->
            read = fn sql, params ->
              rows = q.(sql, params)

              if sql =~ "FROM viewer_samples v" do
                send(parent, :read)
                receive do: (:go -> :ok)
              end

              rows
            end

            Backfill.run(read, now: at(1500), journal: fn -> @empty end)
          end)
        end)
      end)

    assert_receive :read, 5000

    # Our writer's batch: the second category, then the first.
    poll =
      Task.async(fn ->
        unboxed(fn ->
          try do
            Repo.transaction(fn ->
              Ops.apply!({:category, %{id: @category + 1, name: "samplecategory"}, at(900)})
              [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
              send(parent, {:poll, backend})
              receive do: (:go -> :ok)
              Ops.apply!({:category, %{id: @category, name: "samplecategory"}, at(900)})
            end)
          rescue
            e in Postgrex.Error -> e.postgres.code
          end
        end)
      end)

    assert_receive {:poll, backend}, 5000
    send(backfill.pid, :go)
    assert unboxed(fn -> blocked_by(backend) end) =~ "categories"
    send(poll.pid, :go)
    assert {:ok, :ok} = Task.await(poll, 15_000)
    assert {:ok, %{failed: 0, filled: filled}} = Task.await(backfill, 15_000)
    assert filled >= 2

    unboxed(fn ->
      assert Repo.query!("SELECT count(*) FROM viewer_samples WHERE channel_id = $1", [c.id]).rows ==
               [[2]]

      # Each as our writer named it.
      assert Repo.query!("SELECT name FROM categories WHERE id = ANY($1)", [
               [@category, @category + 1]
             ]).rows == [["samplecategory"], ["samplecategory"]]
    end)
  end

  def stall_counts(_event, _measures, %{query: query}, parent) do
    if Process.get(:stalled) && query =~ "count(DISTINCT user_id) FROM chat_stream_users" do
      send(parent, :read_counts)
      receive do: (:resume -> :ok)
    end
  end

  test "the flags a pass's job refreshes for the hours wait their turn behind a rollup job computing the same stream: the hour's peak and the stream's agree",
       %{c: c, sc: sc} do
    # Four days back by the time of the pass: no nightly job computes it again.
    id =
      unboxed(fn ->
        id = stream!(c, at(-1200), at(600))
        # 500 between two readings of 100: flagged, and so no peak.
        samples!(c, id, [{at(0), 100}, {at(60), 500}, {at(180), 100}])
        covered!(c, "api", at(0), at(60))
        covered!(c, "api", at(180), at(600))
        Rollups.stream_stats(id)
        Rollups.hourly(at(0), at(600))
        id
      end)

    # The shadow's reading in our hole: 450, next to which 500 is no outlier.
    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(-1200)]
      )

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'api', $2, $3, true)",
      [sc, at(0), at(600)]
    )

    OtherSide.query!(
      "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers) VALUES ($1, $2, $3, 450)",
      [sc, at(120), ss]
    )

    # The stream's peak, the hour's, the flags and the readings.
    figures = fn ->
      unboxed(fn ->
        Repo.query!(
          """
          SELECT (SELECT peak_viewers FROM stream_stats WHERE stream_id = $1),
                 (SELECT peak_viewers FROM hourly_stats WHERE channel_id = $2 AND hour = $3),
                 (SELECT count(*) FROM viewer_flags WHERE channel_id = $2),
                 (SELECT count(*) FROM viewer_samples WHERE channel_id = $2)
          """,
          [id, c.id, at(0)]
        ).rows
      end)
    end

    assert figures.() == [[100, 100, 1, 3]]
    parent = self()

    :ok =
      :telemetry.attach(
        __MODULE__,
        [:kick_tracker, :repo, :query],
        &__MODULE__.stall_counts/4,
        parent
      )

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    # A rollup job computing the stream, held once it has read the three
    # readings and written their flag again, not yet committed.
    first =
      Task.async(fn ->
        unboxed(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:first, backend})
          Process.put(:stalled, true)
          Rollups.stream_stats(id)
        end)
      end)

    assert_receive {:first, backend}, 5000
    assert_receive :read_counts, 5000
    assert %{failed: 0, filled: 1} = unboxed(fn -> pass(4 * 86_400) end)

    [[args]] =
      unboxed(fn ->
        Repo.query!("SELECT args FROM oban_jobs WHERE worker = $1", [inspect(Reprocess)]).rows
      end)

    # The pass's job: the hours (their flags first), then the stream.
    second = Task.async(fn -> unboxed(fn -> Reprocess.perform(%Oban.Job{args: args}) end) end)
    waited_for = unboxed(fn -> blocked_by(backend) end)
    send(first.pid, :resume)
    assert :ok == Task.await(first)
    assert :ok == Task.await(second)

    # No flag left from the three readings: 500 is the peak, of both.
    assert figures.() == [[500, 500, 0, 4]]
    # The flags' refresh waited for the stream's lock, as the stream's figures do.
    assert waited_for =~ "pg_advisory_xact_lock"
  end

  test "a rollup job claimed while a pass runs doesn't cost the pass its span", %{c: c, sc: sc} do
    old = -5 * 86_400

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'followers', $2, $2, true)",
      [sc, at(120)]
    )

    OtherSide.query!(
      "INSERT INTO follower_samples (channel_id, observed_at, followers) VALUES ($1, $2, 1000)",
      [sc, at(120)]
    )

    # The job of an earlier pass, waiting.
    unboxed(fn -> assert %{filled: 1} = pass(1500) end)

    # Then a reading from five days back, of a stream we have.
    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(old - 600)]
      )

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'api', $2, $2, true)",
      [sc, at(old)]
    )

    OtherSide.query!(
      "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers) VALUES ($1, $2, $3, 500)",
      [sc, at(old), ss]
    )

    unboxed(fn -> stream!(c, at(old - 600), at(old + 600)) end)
    parent = self()

    backfill =
      Task.async(fn ->
        unboxed(fn ->
          Remote.snapshot(OtherSide.url(), fn q ->
            read = fn sql, params ->
              if String.contains?(sql, "FROM viewer_samples v") && !Process.put(:held, true) do
                send(parent, :held)
                receive do: (:go -> :ok)
              end

              q.(sql, params)
            end

            Backfill.run(read, now: at(3000), journal: fn -> @empty end)
          end)
        end)
      end)

    # Oban takes the waiting job mid-pass.
    assert_receive :held, 5000
    conf = Oban.config()
    {:ok, meta} = Oban.Engines.Basic.init(conf, queue: "backfill", limit: 1)
    {:ok, {_, [claimed]}} = unboxed(fn -> Oban.Engines.Basic.fetch_jobs(conf, meta, %{}) end)
    send(backfill.pid, :go)
    assert {:ok, %{failed: 0, filled: 1}} = Task.await(backfill)

    unboxed(fn ->
      jobs =
        Repo.query!("SELECT id FROM oban_jobs WHERE worker = $1 ORDER BY id", [
          inspect(Reprocess)
        ]).rows

      # One job a pass, each with its own span.
      assert [[id], [_]] = jobs
      assert id == claimed.id
      for [id] <- jobs, do: assert(:ok = Reprocess.perform(Repo.get!(Oban.Job, id)))

      assert Repo.query!(
               "SELECT peak_viewers FROM hourly_stats WHERE channel_id = $1 AND hour = $2",
               [c.id, at(old)]
             ).rows == [[500]]
    end)
  end
end
