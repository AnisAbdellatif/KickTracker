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
  alias KickTracker.Collector.{Journal, Ops, Remote, Writer}
  alias KickTracker.{OtherSide, Privacy, Repo, Rollups}
  alias KickTracker.Workers.{Backfill, Reprocess}

  @base ~U[2026-12-01 23:00:00.000000Z]
  @kick_id 7_100_003
  @user 424_243
  @category 88_774_113
  @empty {:ok, %{depth: 0, oldest_at: nil, buried: 0}}

  defp at(s), do: DateTime.add(@base, s)
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp pass(now, journal \\ @empty) do
    {:ok, summary} =
      Remote.snapshot(
        OtherSide.url(),
        &Backfill.run(&1, now: at(now), journal: fn -> journal end)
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

  # The shadow's stream from -1200, and in it one chat minute it vouches
  # for, at 120: three messages of `@user`.
  defp shadow_minute!(sc) do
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

    ss
  end

  # Our writer's batch, not yet committed: two messages of `@user` in
  # `minute`, in the stream from -1200. Returns the task and its backend.
  defp native_chat(c, minute) do
    parent = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Ops.apply!(
              {:chat, c.id,
               [
                 %{
                   minute: at(minute),
                   started_at: at(-1200),
                   users: %{
                     @user => %{messages: 2, first_at: at(minute + 1), last_at: at(minute + 2)}
                   }
                 }
               ]}
            )

            Ops.apply!({:kick_users, [{@user, "someone", at(minute + 2)}]})

            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:written, backend})
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:written, backend}, 5000
    {task, backend}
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
    shadow_minute!(sc)
    id = unboxed(fn -> stream!(c, at(-1200)) end)
    # Our writer's batch: the same chatter, two messages at 600.
    {native, backend} = native_chat(c, 600)

    backfill = Task.async(fn -> unboxed(fn -> pass(900) end) end)
    # The channel's chat lock, which our writer holds until it commits.
    assert unboxed(fn -> blocked_by(backend) end) =~ "pg_advisory_xact_lock(4244"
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

  # The minute's count, its chatter's, the chatter's in the stream, the
  # stream's figures and the hour's, rebuilt from what is committed.
  defp counts(c, id) do
    Rollups.hourly(at(120), at(120), c.id)
    Rollups.stream_stats(id)

    Repo.query!(
      """
      SELECT (SELECT messages FROM chat_minutes WHERE channel_id = $1),
             (SELECT messages FROM chat_minute_users WHERE channel_id = $1),
             (SELECT messages FROM chat_stream_users WHERE stream_id = $2),
             (SELECT messages FROM stream_stats WHERE stream_id = $2),
             (SELECT messages FROM hourly_stats WHERE channel_id = $1)
      """,
      [c.id, id]
    ).rows
  end

  test "our writer and a pass counting the same minute: the pass waits for the writer, and leaves it the minute",
       %{c: c, sc: sc} do
    shadow_minute!(sc)
    id = unboxed(fn -> stream!(c, at(-1200)) end)
    # Our writer's batch, late: the shadow's chatter, two messages in the
    # minute the pass is about to copy. Our journal's oldest write is from
    # long after that minute, so nothing holds the minute back.
    {native, backend} = native_chat(c, 120)

    backfill =
      Task.async(fn ->
        unboxed(fn -> pass(900, {:ok, %{depth: 1, oldest_at: at(850), buried: 0}}) end)
      end)

    waited_for = unboxed(fn -> blocked_by(backend) end)
    send(native.pid, :commit)
    assert {:ok, _} = Task.await(native)
    assert %{failed: 0, filled: 0} = Task.await(backfill)

    unboxed(fn ->
      # Ours, and nothing of the shadow's added to it or written over it.
      assert counts(c, id) == [[2, 2, 2, 2, 2]]

      assert Repo.query!("SELECT 1 FROM oban_jobs WHERE worker = $1", [inspect(Reprocess)]).rows ==
               []

      # Nor by a later pass: a minute we count differently stays ours, and a hole.
      assert %{failed: 0, filled: 0} = pass(1200)
      assert counts(c, id) == [[2, 2, 2, 2, 2]]

      assert Repo.query!(
               "SELECT 1 FROM coverage WHERE channel_id = $1 AND collector = 'shadow'",
               [
                 c.id
               ]
             ).rows == []
    end)

    # It waited for the channel's chat lock, which our writer holds until it commits.
    assert waited_for =~ "pg_advisory_xact_lock(4244"
  end

  test "a minute written meanwhile by what doesn't take the chat lock: the piece rolls back, nothing is added",
       %{c: c, sc: sc} do
    shadow_minute!(sc)
    id = unboxed(fn -> stream!(c, at(-1200)) end)
    parent = self()

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.query!(
              "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 2)",
              [c.id, at(120), @user]
            )

            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:holding, backend})
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:holding, backend}, 5000
    backfill = Task.async(fn -> unboxed(fn -> pass(900) end) end)
    assert unboxed(fn -> blocked_by(backend) end) =~ "chat_minute_users"
    send(holder.pid, :commit)
    assert {:ok, :ok} = Task.await(holder)
    assert %{failed: 1, filled: 0} = Task.await(backfill)

    unboxed(fn ->
      assert Repo.query!("SELECT messages FROM chat_minute_users WHERE channel_id = $1", [c.id]).rows ==
               [[2]]

      for {table, key, value} <- [
            {"chat_minutes", "channel_id", c.id},
            {"chat_stream_users", "stream_id", id},
            {"coverage", "channel_id", c.id}
          ],
          do: assert(Repo.query!("SELECT 1 FROM #{table} WHERE #{key} = $1", [value]).rows == [])

      assert Repo.query!("SELECT 1 FROM oban_jobs WHERE worker = $1", [inspect(Reprocess)]).rows ==
               []
    end)
  end

  test "our writer, a chatter's name written, waiting to write the channel's chat while a pass copies that chatter: neither waits for the other in a circle",
       %{c: c, sc: sc} do
    shadow_minute!(sc)
    parent = self()

    # The chatter is in our stream already: his row there is held, so the
    # pass stops inside its chat piece, the channel's chat lock taken.
    id =
      unboxed(fn ->
        id = stream!(c, at(-1200))

        Repo.query!(
          "INSERT INTO chat_stream_users (stream_id, user_id, messages, first_at, last_at) VALUES ($1, $2, 1, $3, $3)",
          [id, @user, at(-600)]
        )

        id
      end)

    holder =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            Repo.query!("SELECT 1 FROM chat_stream_users WHERE stream_id = $1 FOR UPDATE", [id])
            [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:holding, backend})
            receive do: (:commit -> :ok)
          end)
        end)
      end)

    assert_receive {:holding, backend}, 5000
    backfill = Task.async(fn -> unboxed(fn -> pass(900) end) end)
    assert unboxed(fn -> blocked_by(backend) end) =~ "chat_stream_users"

    # The real writer, on a connection of its own outside the sandbox. Its
    # batch: the chatter's name (as another channel he chats in wrote it),
    # then this channel's chat, two messages of his at 600.
    path = Path.join(System.tmp_dir!(), "race_#{System.unique_integer([:positive])}.sqlite3")
    start_supervised!({Journal, path: path, name: :race_journal})
    journal_id = Journal.id(:race_journal)

    on_exit(fn ->
      for f <- Path.wildcard(path <> "*"), do: File.rm(f)

      unboxed(fn ->
        Repo.query!("DELETE FROM collector_journal_marks WHERE journal_id = $1", [journal_id])
      end)
    end)

    writer =
      start_supervised!(
        {Writer,
         name: :race_writer, journal: :race_journal, lease: "test-lease", shutdown_drain_ms: 0}
      )

    owner =
      Task.async(fn ->
        Sandbox.checkout(Repo, sandbox: false)
        Sandbox.allow(Repo, self(), writer)
        send(parent, :allowed)
        receive do: (:done -> Sandbox.checkin(Repo))
      end)

    assert_receive :allowed, 5000

    :ok =
      Journal.append_to(
        :race_journal,
        [
          {:kick_users, [{@user, "someone", at(602)}]},
          {:chat, c.id,
           [
             %{
               minute: at(600),
               started_at: at(-1200),
               users: %{@user => %{messages: 2, first_at: at(601), last_at: at(602)}}
             }
           ]}
        ],
        0
      )

    drain = Task.async(fn -> Writer.drain(:race_writer, 30_000) end)

    # The writer waits for the chat lock; past the time Postgres takes to
    # look for a circle, so one made from here on would be the pass's to pay.
    unboxed(fn ->
      waits = fn waits, tries ->
        case Repo.query!(
               "SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND classid = 4244 AND NOT granted"
             ).rows do
          [] when tries > 0 -> Process.sleep(20) && waits.(waits, tries - 1)
          [] -> flunk("the writer didn't wait for the chat lock")
          _ -> :ok
        end
      end

      waits.(waits, 250)

      [[deadlock_ms]] =
        Repo.query!("SELECT setting::int FROM pg_settings WHERE name = 'deadlock_timeout'").rows

      Process.sleep(deadlock_ms + 300)
    end)

    send(holder.pid, :commit)
    assert {:ok, :ok} = Task.await(holder)
    assert %{failed: 0, filled: 2} = Task.await(backfill, 15_000)
    assert :ok = Task.await(drain, 30_000)
    send(owner.pid, :done)
    Task.await(owner)

    unboxed(fn ->
      assert Repo.query!(
               "SELECT messages FROM chat_minute_users WHERE channel_id = $1 ORDER BY minute",
               [c.id]
             ).rows == [[3], [2]]

      assert Repo.query!("SELECT messages FROM chat_stream_users WHERE stream_id = $1", [id]).rows ==
               [[6]]

      assert Repo.query!("SELECT username FROM kick_users WHERE id = $1", [@user]).rows ==
               [["someone"]]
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

  test "two rollup jobs of one pass computing the same stream: the one that read first doesn't write over the other",
       %{c: c, sc: sc} do
    # Four days back by the time of the pass: no nightly job computes it again.
    id = unboxed(fn -> stream!(c, at(-1200), at(600)) end)

    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(-1200)]
      )

    for source <- ["api", "chat"] do
      OtherSide.query!(
        "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, $2, $3, $3, true)",
        [sc, source, at(120)]
      )
    end

    OtherSide.query!(
      "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers) VALUES ($1, $2, $3, 500)",
      [sc, at(120), ss]
    )

    OtherSide.query!(
      "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) VALUES ($1, $2, $3, 3, 1)",
      [sc, at(120), ss]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 3)",
      [sc, at(120), @user]
    )

    parent = self()

    :ok =
      :telemetry.attach(
        __MODULE__,
        [:kick_tracker, :repo, :query],
        &__MODULE__.stall_counts/4,
        parent
      )

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    jobs = fn ->
      unboxed(fn ->
        Repo.query!("SELECT args FROM oban_jobs WHERE worker = $1 ORDER BY id", [
          inspect(Reprocess)
        ]).rows
      end)
    end

    # The pass, held between its readings' piece and its chat's.
    backfill =
      Task.async(fn ->
        unboxed(fn ->
          Remote.snapshot(OtherSide.url(), fn q ->
            read = fn sql, params ->
              if sql =~ "FROM chat_minutes m" do
                send(parent, :before_chat)
                receive do: (:go -> :ok)
              end

              q.(sql, params)
            end

            Backfill.run(read, now: at(4 * 86_400), journal: fn -> @empty end)
          end)
        end)
      end)

    assert_receive :before_chat, 5000
    # The readings' job, held once it has read the stream's chat: none yet.
    [[readings_job]] = jobs.()

    first =
      Task.async(fn ->
        Process.put(:stalled, true)
        unboxed(fn -> Reprocess.perform(%Oban.Job{args: readings_job}) end)
      end)

    assert_receive :read_counts, 5000
    send(backfill.pid, :go)
    assert {:ok, %{failed: 0}} = Task.await(backfill)
    [[^readings_job], [chat_job]] = jobs.()

    # The chat's job, whole, or as far as the first one lets it.
    second =
      Task.async(fn ->
        result = unboxed(fn -> Reprocess.perform(%Oban.Job{args: chat_job}) end)
        send(parent, :second_done)
        result
      end)

    waiting = fn waiting, tries ->
      receive do
        :second_done -> :done
      after
        20 ->
          case unboxed(fn ->
                 Repo.query!("SELECT 1 FROM pg_locks WHERE locktype = 'advisory' AND NOT granted").rows
               end) do
            [] when tries > 0 -> waiting.(waiting, tries - 1)
            [] -> flunk("the second job neither finished nor waited")
            _ -> :waiting
          end
      end
    end

    waiting.(waiting, 250)
    send(first.pid, :resume)
    assert :ok == Task.await(first)
    assert :ok == Task.await(second)

    unboxed(fn ->
      # The stream's figures, its chatters' rows, the hour's, the minute's.
      assert Repo.query!(
               """
               SELECT (SELECT messages FROM stream_stats WHERE stream_id = $1),
                      (SELECT sum(messages)::int FROM chat_stream_users WHERE stream_id = $1),
                      (SELECT sum(messages)::int FROM hourly_stats WHERE channel_id = $2),
                      (SELECT messages FROM chat_minutes WHERE channel_id = $2)
               """,
               [id, c.id]
             ).rows == [[3, 3, 3, 3]]
    end)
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
          Remote.snapshot(OtherSide.url(), fn q ->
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
    {:ok, meta} = Oban.Engines.Basic.init(conf, queue: "backfill", limit: 1)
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
