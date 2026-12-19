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
  @empty {:ok, %{depth: 0, oldest_at: nil, buried: 0}}

  defp at(s), do: DateTime.add(@base, s, :second)
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp pass(opts \\ []) do
    opts = Keyword.merge([now: at(1000), journal: fn -> @empty end], opts)
    {:ok, summary} = Remote.snapshot(OtherSide.url(), &Backfill.run(&1, opts))
    summary
  end

  setup do
    OtherSide.reset!()

    id =
      unboxed(fn ->
        ch = channel!(kick_user_id: 7_100_002)
        for s <- -600..0//60, do: Coverage.mark([ch.id], "api", true, at(s), 150)
        # The stream the shadow's reading is of: ours too.
        stream!(ch, at(-7200))
        ch.id
      end)

    on_exit(fn ->
      unboxed(fn ->
        for table <- ~w(coverage viewer_samples streams),
            do: Repo.query!("DELETE FROM #{table} WHERE channel_id = $1", [id])

        Repo.query!("DELETE FROM channels WHERE id = $1", [id])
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
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, 'api', $2, $3, true)",
      [sc, at(-600), at(1000)]
    )

    OtherSide.query!(
      "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers) VALUES ($1, $2, $3, 30)",
      [sc, at(120), ss]
    )

    %{id: id}
  end

  test "the second is skipped while the first runs; a reading is copied once", %{id: id} do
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
    assert %{filled: 1} = Task.await(first, 30_000)
    assert %{filled: 0} = unboxed(fn -> pass() end)

    unboxed(fn ->
      assert Repo.query!(
               "SELECT observed_at, viewers FROM viewer_samples WHERE channel_id = $1",
               [id]
             ).rows == [[at(120), 30]]

      assert Repo.query!(
               "SELECT count(*) FROM coverage WHERE channel_id = $1 AND collector = 'shadow'",
               [id]
             ).rows == [[1]]

      assert Repo.query!("SELECT count(*) FROM oban_jobs WHERE worker = $1", [
               "KickTracker.Workers.Reprocess"
             ]).rows == [[1]]
    end)
  end
end
