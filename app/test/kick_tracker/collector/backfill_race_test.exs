defmodule KickTracker.Collector.BackfillRaceTest do
  @moduledoc """
  A `Workers.Backfill` pass and our own collection writing at the same
  moment, on real connections outside the test sandbox, so the row and
  advisory locks are really contended. Everything written is deleted after.
  """

  use ExUnit.Case, async: false
  @moduletag :capture_log

  import KickTracker.Fixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias KickTracker.Collector.{Ops, Remote}
  alias KickTracker.{OtherSide, Privacy, Repo}
  alias KickTracker.Workers.{Backfill, Reprocess}

  @base ~U[2026-12-01 23:00:00.000000Z]
  @kick_id 7_100_003
  @user 424_243
  @category 88_774_113
  @empty {:ok, %{depth: 0, oldest_at: nil, buried: 0}}

  defp at(s), do: DateTime.add(@base, s)
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp pass(now) do
    {:ok, summary} =
      Remote.with_conn(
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

    c = unboxed(fn -> channel!(kick_user_id: @kick_id) end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!(
          "DELETE FROM chat_stream_users WHERE stream_id IN (SELECT id FROM streams WHERE channel_id = $1)",
          [c.id]
        )

        for table <-
              ~w(hourly_stats stream_stats viewer_flags follower_samples viewer_samples
                 chat_minute_users chat_minutes coverage streams),
            do: Repo.query!("DELETE FROM #{table} WHERE channel_id = $1", [c.id])

        Repo.query!("DELETE FROM channels WHERE id = $1", [c.id])
        Repo.query!("DELETE FROM kick_users WHERE id = $1", [@user])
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

    for {table, values} <- [
          {"coverage",
           "(channel_id, source, from_at, to_at, ok) VALUES ($1, 'chat', $2, $2, true)"},
          {"chat_minutes", "(channel_id, minute, messages, chatters) VALUES ($1, $2, 3, 1)"}
        ],
        do: OtherSide.query!("INSERT INTO #{table} #{values}", [sc, at(120)])

    OtherSide.query!(
      "INSERT INTO kick_users (id, username, seen_at) VALUES ($1, 'someone', now())",
      [@user]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 3)",
      [sc, at(120), @user]
    )

    parent = self()

    # Our own writer, holding that user's row.
    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.query!(
              "INSERT INTO kick_users (id, username, seen_at) VALUES ($1, 'someone', now())",
              [@user]
            )

            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:holding, backend})
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:holding, backend}, 5000
    {:ok, backfill} = Task.start(fn -> unboxed(fn -> pass(1200) end) end)
    assert unboxed(fn -> blocked_by(backend) end) =~ "kick_users"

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

    unboxed(fn ->
      # The readings' piece was committed, with its coverage and its job.
      assert Repo.query!("SELECT count(*) FROM viewer_samples WHERE channel_id = $1", [c.id]).rows ==
               [[11]]

      assert Repo.query!(
               "SELECT count(*) FROM coverage WHERE channel_id = $1 AND source = 'api' AND collector = 'shadow'",
               [c.id]
             ).rows == [[11]]

      assert [[%{"channel_id" => channel_id}]] =
               Repo.query!("SELECT args FROM oban_jobs WHERE worker = $1", [inspect(Reprocess)]).rows

      assert channel_id == c.id
      # The chat piece was not: no minute, no chatter, no period.
      for table <- ~w(chat_minutes chat_minute_users),
          do:
            assert(Repo.query!("SELECT 1 FROM #{table} WHERE channel_id = $1", [c.id]).rows == [])

      assert Repo.query!("SELECT 1 FROM coverage WHERE channel_id = $1 AND source = 'chat'", [
               c.id
             ]).rows ==
               []

      # Its lock went with its connection: the next pass runs, and finishes the job.
      assert %{failed: 0, filled: 2} = summary = pass(1500)
      refute Map.has_key?(summary, :locked)

      assert Repo.query!("SELECT messages FROM chat_minutes WHERE channel_id = $1", [c.id]).rows ==
               [[3]]

      assert Repo.query!("SELECT count(*) FROM oban_jobs WHERE worker = $1", [inspect(Reprocess)]).rows ==
               [[2]]
    end)
  end

  test "our writer and a pass counting the same chatter in the same stream: both counts stand",
       %{c: c, sc: sc} do
    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(-1200)]
      )

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'chat', $2, $2, true)",
      [sc, at(120)]
    )

    OtherSide.query!(
      "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) VALUES ($1, $2, $3, 3, 1)",
      [sc, at(120), ss]
    )

    OtherSide.query!(
      "INSERT INTO kick_users (id, username, seen_at) VALUES ($1, 'someone', now())",
      [@user]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 3)",
      [sc, at(120), @user]
    )

    id = unboxed(fn -> stream!(c, at(-1200)) end)
    parent = self()

    # Our writer's batch: the same chatter, two messages at 600, in the
    # same stream; not yet committed.
    native =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Ops.apply!(
              {:chat, c.id,
               [
                 %{
                   minute: at(600),
                   started_at: at(-1200),
                   users: %{@user => %{messages: 2, first_at: at(601), last_at: at(602)}}
                 }
               ]}
            )

            Ops.apply!({:kick_users, [{@user, "someone", at(602)}]})

            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:written, backend})
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:written, backend}, 5000
    backfill = Task.async(fn -> unboxed(fn -> pass(900) end) end)
    assert unboxed(fn -> blocked_by(backend) end) =~ ~r/chat_stream_users|kick_users/
    send(native.pid, :commit)
    assert {:ok, _} = Task.await(native)
    assert %{failed: 0, filled: 2} = Task.await(backfill)

    unboxed(fn ->
      assert Repo.query!("SELECT messages FROM chat_stream_users WHERE stream_id = $1", [id]).rows ==
               [[5]]

      assert Repo.query!(
               "SELECT messages FROM chat_minute_users WHERE channel_id = $1 ORDER BY minute",
               [c.id]
             ).rows == [[3], [2]]
    end)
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

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'chat', $2, $2, true)",
      [sc, at(old)]
    )

    OtherSide.query!(
      "INSERT INTO chat_minutes (channel_id, minute, messages, chatters) VALUES ($1, $2, 3, 1)",
      [sc, at(old)]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 3)",
      [sc, at(old), @user]
    )

    parent = self()

    backfill =
      Task.async(fn ->
        unboxed(fn ->
          Remote.with_conn(OtherSide.url(), fn q ->
            read = fn sql, params ->
              if String.contains?(sql, "FROM chat_minutes m") && !Process.put(:held, true) do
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
    {:ok, meta} = Oban.Engines.Basic.init(conf, queue: "kick", limit: 1)
    {:ok, {_, [claimed]}} = unboxed(fn -> Oban.Engines.Basic.fetch_jobs(conf, meta, %{}) end)
    send(backfill.pid, :go)
    assert {:ok, %{failed: 0}} = Task.await(backfill)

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
               "SELECT messages FROM hourly_stats WHERE channel_id = $1 AND hour = $2",
               [c.id, at(old)]
             ).rows == [[3]]
    end)
  end

  test "native chat restored while a pass waits for the privacy lock is left alone", %{
    c: c,
    sc: sc
  } do
    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'chat', $2, $2, true)",
      [sc, at(120)]
    )

    OtherSide.query!(
      "INSERT INTO chat_minutes (channel_id, minute, messages, chatters) VALUES ($1, $2, 3, 1)",
      [sc, at(120)]
    )

    OtherSide.query!(
      "INSERT INTO kick_users (id, username, seen_at) VALUES ($1, 'someone', now())",
      [@user]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 3)",
      [sc, at(120), @user]
    )

    parent = self()

    # A restore (Transfer.Import) holds the privacy lock while it writes our
    # own chat coverage back.
    restore =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Privacy.lock!()
            covered!(c, "chat", at(0), at(540))
            send(parent, :restoring)
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive :restoring, 5000
    backfill = Task.async(fn -> unboxed(fn -> pass(900) end) end)
    assert Task.yield(backfill, 500) == nil
    send(restore.pid, :commit)
    Task.await(restore)
    assert %{failed: 0} = Task.await(backfill)

    unboxed(fn ->
      assert Repo.query!("SELECT 1 FROM chat_minutes WHERE channel_id = $1", [c.id]).rows == []

      assert Repo.query!("SELECT collector FROM coverage WHERE channel_id = $1", [c.id]).rows ==
               [[nil]]
    end)
  end
end
