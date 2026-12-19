defmodule KickTracker.Collector.BackfillConcurrencyTest do
  @moduledoc """
  Two `Workers.Backfill` passes at once, on two real connections outside
  the test sandbox (a sandbox transaction would hold the locks a pass's
  first write to a new hypertable chunk waits for), so the advisory lock is
  really contended. Everything written is deleted after.
  """

  use ExUnit.Case, async: false
  @moduletag :capture_log

  import KickTracker.Fixtures
  alias Ecto.Adapters.SQL.Sandbox
  alias KickTracker.Collector.Remote
  alias KickTracker.OtherSide
  alias KickTracker.Repo
  alias KickTracker.Stats.Coverage
  alias KickTracker.Workers.Backfill

  @base ~U[2026-12-01 23:00:00.000000Z]
  @user 424_242
  @empty {:ok, %{depth: 0, oldest_at: nil, buried: 0}}

  defp at(s), do: DateTime.add(@base, s, :second)
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp pass(opts \\ []) do
    opts = Keyword.merge([now: at(1000), journal: fn -> @empty end], opts)
    {:ok, summary} = Remote.with_conn(OtherSide.url(), &Backfill.run(&1, opts))
    summary
  end

  setup do
    OtherSide.reset!()

    id =
      unboxed(fn ->
        ch = channel!(kick_user_id: 7_100_002)
        for s <- -600..0//60, do: Coverage.mark([ch.id], "chat", true, at(s), 150)
        # The stream the shadow counts its minute in: ours too.
        stream!(ch, at(-7200))
        ch.id
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.query!(
          "DELETE FROM chat_stream_users WHERE stream_id IN (SELECT id FROM streams WHERE channel_id = $1)",
          [id]
        )

        for table <- ~w(coverage chat_minute_users chat_minutes streams),
            do: Repo.query!("DELETE FROM #{table} WHERE channel_id = $1", [id])

        Repo.query!("DELETE FROM channels WHERE id = $1", [id])
        Repo.query!("DELETE FROM kick_users WHERE id = $1", [@user])
        Repo.query!("DELETE FROM collector_nodes WHERE id = 'shadow'")
        Repo.query!("DELETE FROM oban_jobs WHERE worker = 'KickTracker.Workers.Reprocess'")
      end)
    end)

    [[sc]] =
      OtherSide.query!(
        "INSERT INTO channels (kick_user_id, slug, timezone, tracked_since, active, public, inserted_at, updated_at) VALUES (7100002, 'somestreamer', 'Etc/UTC', now(), true, true, now(), now()) RETURNING id"
      )

    [[ss]] =
      OtherSide.query!(
        "INSERT INTO streams (channel_id, started_at) VALUES ($1, $2) RETURNING id",
        [sc, at(-7200)]
      )

    OtherSide.query!(
      "INSERT INTO kick_users (id, username, seen_at) VALUES ($1, 'someone', now())",
      [@user]
    )

    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'chat', $2, $3, true)",
      [sc, at(-600), at(1000)]
    )

    OtherSide.query!(
      "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) VALUES ($1, $2, $3, 3, 1)",
      [sc, at(120), ss]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, 3)",
      [sc, at(120), @user]
    )

    %{id: id}
  end

  test "the second is skipped while the first runs; chat isn't counted twice", %{id: id} do
    test = self()

    held = fn ->
      send(test, {:holding, self()})

      receive do
        :go -> @empty
      end
    end

    first = Task.async(fn -> unboxed(fn -> pass(journal: held) end) end)
    assert_receive {:holding, holder}, 5_000
    assert %{locked: true, filled: 0} = unboxed(fn -> pass() end)
    send(holder, :go)
    assert %{filled: filled} = Task.await(first, 30_000)
    assert filled > 0
    assert %{filled: 0} = unboxed(fn -> pass() end)

    unboxed(fn ->
      assert Repo.query!("SELECT messages FROM chat_minute_users WHERE channel_id = $1", [id]).rows ==
               [[3]]

      assert Repo.query!(
               "SELECT u.messages FROM chat_stream_users u JOIN streams s ON s.id = u.stream_id WHERE s.channel_id = $1",
               [id]
             ).rows == [[3]]
    end)
  end
end
