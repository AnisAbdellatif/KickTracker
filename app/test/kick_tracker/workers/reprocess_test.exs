defmodule KickTracker.Workers.ReprocessTest do
  use KickTracker.DataCase, async: false
  use Oban.Testing, repo: KickTracker.Repo

  import KickTracker.Fixtures
  alias KickTracker.{Events, TestKick}
  alias KickTracker.Events.Envelope
  alias KickTracker.Workers.Reprocess

  test "replaying stored events restores facts that are missing, and duplicates nothing" do
    c = channel!()
    b = TestKick.user(c.kick_user_id, "somestreamer")

    {:ok, e} =
      TestKick.message("channel.followed", %{
        "broadcaster" => b,
        "follower" => TestKick.user(5, "fan")
      })
      |> Envelope.decode()

    {:ok, _} = Events.ingest([e])

    # Lost somehow (a handler bug fixed since, say).
    Repo.query!("DELETE FROM follows")

    range = %{
      "from" => DateTime.to_iso8601(DateTime.add(e.occurred_at, -60)),
      "to" => DateTime.to_iso8601(DateTime.add(e.occurred_at, 60))
    }

    assert :ok =
             perform_job(Reprocess, Map.merge(range, %{"kind" => "replay", "channel_id" => c.id}))

    assert :ok = perform_job(Reprocess, Map.merge(range, %{"kind" => "replay"}))
    assert [%{user_id: 5}] = rows("follows", ["message_id"])

    # The rollups of the same range follow, after the replay: before,
    # facts replayed further back than two days never reached them.
    assert_enqueued(worker: Reprocess, args: Map.put(range, "kind", "rollups"))
  end

  test "recomputing rollups fills the stream's figures" do
    c = channel!()
    s = stream!(c, ~U[2026-03-02 20:00:00Z], ~U[2026-03-02 21:00:00Z])
    samples!(c, s, [{~U[2026-03-02 20:10:00Z], 50}])

    assert :ok =
             perform_job(Reprocess, %{
               "kind" => "rollups",
               "from" => "2026-03-02T19:00:00Z",
               "to" => "2026-03-02T22:00:00Z"
             })

    assert [%{peak_viewers: 50}] = rows("stream_stats", ["stream_id"])
    assert [%{peak_viewers: 50}] = rows("hourly_stats", ["hour"])
  end

  test "recomputing a merged part's range recomputes the stream it is part of" do
    c = channel!()
    a = stream!(c, ~U[2026-03-02 18:00:00Z], ~U[2026-03-02 19:00:00Z])
    b = stream!(c, ~U[2026-03-02 20:00:00Z], ~U[2026-03-02 21:00:00Z])
    samples!(c, b, [{~U[2026-03-02 20:10:00Z], 70}])

    Repo.query!(
      "INSERT INTO stream_overrides (kind, stream_id, other_stream_id, inserted_at) VALUES ('merge', $1, $2, now())",
      [a, b]
    )

    # Only b's hours: a (the root) is outside the range, but shows b's figures.
    assert :ok =
             perform_job(Reprocess, %{
               "kind" => "rollups",
               "from" => "2026-03-02T19:30:00Z",
               "to" => "2026-03-02T22:00:00Z"
             })

    assert %{peak_viewers: 70} =
             Enum.find(rows("stream_stats", ["stream_id"]), &(&1.stream_id == a))
  end

  test "a channel's job recomputes its hours and the streams it names, and no other channel's" do
    [c, other] = [channel!(), channel!()]
    # Ended before the range, with a reading in it (one copied from the
    # shadow, project.md §10.5): only naming it has its figures rebuilt.
    s = stream!(c, ~U[2026-03-02 17:00:00Z], ~U[2026-03-02 18:00:00Z])
    o = stream!(other, ~U[2026-03-02 20:00:00Z], ~U[2026-03-02 21:00:00Z])
    samples!(c, s, [{~U[2026-03-02 20:10:00Z], 50}])
    samples!(other, o, [{~U[2026-03-02 20:10:00Z], 80}])
    KickTracker.Rollups.hourly(~U[2026-03-02 20:00:00Z], ~U[2026-03-02 20:00:00Z])

    samples!(c, s, [{~U[2026-03-02 20:11:00Z], 60}])
    samples!(other, o, [{~U[2026-03-02 20:11:00Z], 90}])

    assert :ok =
             perform_job(Reprocess, %{
               "kind" => "rollups",
               "channel_id" => c.id,
               "from" => "2026-03-02T20:00:00Z",
               "to" => "2026-03-02T20:30:00Z",
               # One deleted since the job was queued is left out.
               "stream_ids" => [s, s + o + 1_000_000]
             })

    assert [%{stream_id: ^s, samples: 2, peak_viewers: 60}] = rows("stream_stats", ["stream_id"])

    assert Enum.sort(for h <- rows("hourly_stats", ["hour"]), do: {h.channel_id, h.peak_viewers}) ==
             Enum.sort([{c.id, 60}, {other.id, 80}])
  end

  test "a backfill job rebuilds only the hours it copied into, however long its stream" do
    c = channel!()
    s = stream!(c, ~U[2026-02-01 00:00:00Z], ~U[2026-03-03 00:00:00Z])
    samples!(c, s, for(h <- 0..719, do: {DateTime.add(~U[2026-02-01 00:00:30Z], h * 3600), 100}))

    perform_job(Reprocess, %{
      "kind" => "rollups",
      "channel_id" => c.id,
      "from" => "2026-02-15T12:27:29Z",
      "to" => "2026-02-15T12:32:31Z",
      "stream_ids" => [s]
    })

    # Before, it rebuilt every hour of the stream's readings (720).
    assert [%{hour: ~U[2026-02-15 12:00:00.000000Z]}] = rows("hourly_stats", ["hour"])
  end
end
