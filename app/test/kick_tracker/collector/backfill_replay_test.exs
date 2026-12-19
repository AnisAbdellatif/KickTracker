defmodule KickTracker.Collector.BackfillReplayTest do
  @moduledoc """
  `Workers.Backfill` replayed pass by pass at fixed times (`now:`), against
  the shadow's real database (`KickTracker.OtherSide`), with our coverage
  written by the real `Coverage.mark/5` where it matters and the shadow's
  rows appearing between passes: what is copied, what is recorded, what
  waits, and that a pass over unchanged input changes nothing. Every pass
  here is also checked to leave `streams` and `stream_changes` as they
  were, to the tuple: those are our collection's alone.
  """

  use KickTracker.DataCase, async: false
  use ExUnitProperties
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import KickTracker.Fixtures
  alias KickTracker.Collector.{Journal, Ops, Remote, Writer}
  alias KickTracker.{Events, OtherSide, Privacy, Reports, Rollups, Series, Stats, TestKick}
  alias KickTracker.Events.Envelope
  alias KickTracker.Stats.Coverage
  alias KickTracker.Tracking.ChannelServer
  alias KickTracker.Workers.{Backfill, Reprocess}

  @base ~U[2026-12-01 23:00:00.000000Z]
  @gap %{"api" => 150, "chat" => 150, "subscribers" => 660, "followers" => 1000}
  @user 424_242

  # Seconds (float allowed) from 23:00:00, to the microsecond.
  defp at(s), do: DateTime.add(@base, round(s * 1_000_000), :microsecond)
  defp secs(%DateTime{} = t), do: DateTime.diff(t, @base, :microsecond) / 1_000_000

  setup do
    OtherSide.reset!()
    c = channel!(kick_user_id: 7_100_001)
    # The stream the shadow saw live, which we saw too.
    stream!(c, at(-7200))

    [[sc]] =
      OtherSide.query!(
        "INSERT INTO channels (kick_user_id, slug, timezone, tracked_since, active, public, inserted_at, updated_at) VALUES (7100001, 'somestreamer', 'Etc/UTC', now(), true, true, now(), now()) RETURNING id"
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

    %{c: c, sc: sc, ss: ss}
  end

  # --- the two sides -----------------------------------------------------------

  @empty {:ok, %{depth: 0, oldest_at: nil, buried: 0}}

  defp pass(now_s, opts \\ []) do
    opts = Keyword.merge([now: at(now_s), journal: fn -> @empty end], opts)
    before = ours_alone()
    {:ok, summary} = Remote.snapshot(OtherSide.url(), &Backfill.run(&1, opts))
    assert ours_alone() == before
    summary
  end

  # What only our collection may write, to the tuple: an update, even to
  # the same values, moves `ctid`.
  defp ours_alone do
    for table <- ~w(streams stream_changes),
        do:
          Repo.query!("SELECT ctid::text, xmin::text, cmin::text, t.* FROM #{table} t ORDER BY 1").rows
  end

  # Our outcomes, through the real Coverage.mark/5.
  defp mark!(c, source, times, ok \\ true),
    do: for(s <- times, do: Coverage.mark([c.id], source, ok, at(s), @gap[source]))

  defp shadow_cover!(sc, source, from_s, to_s) do
    OtherSide.query!(
      "INSERT INTO coverage (channel_id, source, from_at, to_at, ok) VALUES ($1, $2, $3, $4, true)",
      [sc, source, at(from_s), at(to_s)]
    )
  end

  defp shadow_extend!(sc, source, to_s) do
    OtherSide.query!(
      "UPDATE coverage SET to_at = $3 WHERE id = (SELECT id FROM coverage WHERE channel_id = $1 AND source = $2 ORDER BY to_at DESC LIMIT 1)",
      [sc, source, at(to_s)]
    )
  end

  defp shadow_sample!(sc, ss, s, viewers \\ 500) do
    OtherSide.query!(
      "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers) VALUES ($1, $2, $3, $4)",
      [sc, at(s), ss, viewers]
    )
  end

  defp shadow_reading!(sc, "subscribers", s),
    do:
      OtherSide.query!(
        "INSERT INTO subscriber_samples (channel_id, observed_at, active, active_gifted, canceled) VALUES ($1, $2, 10, 1, 0)",
        [sc, at(s)]
      )

  defp shadow_reading!(sc, "followers", s),
    do:
      OtherSide.query!(
        "INSERT INTO follower_samples (channel_id, observed_at, followers) VALUES ($1, $2, 1000)",
        [sc, at(s)]
      )

  defp shadow_chat!(sc, ss, minute_s, messages) do
    OtherSide.query!(
      "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) VALUES ($1, $2, $3, $4, 1)",
      [sc, at(minute_s), ss, messages]
    )

    OtherSide.query!(
      "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, $4)",
      [sc, at(minute_s), @user, messages]
    )
  end

  # --- what we have ------------------------------------------------------------

  defp imported(c, source) do
    for r <- rows("coverage", ["from_at", "to_at"]),
        r.channel_id == c.id and r.source == source and r.collector == "shadow",
        do: {secs(r.from_at), secs(r.to_at)}
  end

  defp native(c, source) do
    for r <- rows("coverage", ["from_at", "to_at"]),
        r.channel_id == c.id and r.source == source and r.collector == nil,
        do: {secs(r.from_at), secs(r.to_at), r.ok}
  end

  defp times(table, c) do
    for r <- rows(table, ["observed_at"]), r.channel_id == c.id, do: secs(r.observed_at)
  end

  defp chat(c) do
    for r <- rows("chat_minutes", ["minute"]),
        r.channel_id == c.id,
        into: %{},
        do: {secs(r.minute), r.messages}
  end

  defp jobs,
    do:
      Repo.query!(
        "SELECT args FROM oban_jobs WHERE worker = 'KickTracker.Workers.Reprocess' ORDER BY id"
      ).rows

  # The rollup jobs the passes queued, run as Oban would.
  defp run_jobs!, do: for([args] <- jobs(), do: :ok = Reprocess.perform(%Oban.Job{args: args}))

  defp our_stream(c, start_s) do
    [[id]] =
      Repo.query!("SELECT id FROM streams WHERE channel_id = $1 AND started_at = $2", [
        c.id,
        at(start_s)
      ]).rows

    id
  end

  # Everything a pass may write, but the shadow's heartbeat row.
  defp everything do
    for table <-
          ~w(viewer_samples subscriber_samples follower_samples chat_minutes chat_minute_users
                   chat_stream_users streams stream_changes kick_users categories coverage oban_jobs),
        do: Repo.query!("SELECT * FROM #{table} ORDER BY 1, 2").rows
  end

  # --- scenarios -----------------------------------------------------------------

  test "the incident: what a pass leaves unsettled, the next pass copies", %{c: c, sc: sc, ss: ss} do
    # We polled until 23:05:00 and resumed at 23:09:00.46; the shadow polled
    # all along, at :32 of each minute, and heard a message at 23:08.
    for source <- ["api", "chat"] do
      mark!(c, source, Enum.to_list(-600..300//60) ++ [540.46, 600.46])
      shadow_cover!(sc, source, -600, 600.5)
    end

    for s <- -568..572//60, do: shadow_sample!(sc, ss, s)
    shadow_chat!(sc, ss, 480, 3)

    assert %{filled: 1} = pass(600.75)
    # Settled up to 23:08:00.75: the 23:06:32 reading, with a claim of its own.
    assert 392.0 in times("viewer_samples", c)
    refute 452.0 in times("viewer_samples", c)
    assert imported(c, "api") == [{392.0, 392.0}]
    assert imported(c, "chat") == []

    # Five minutes later, both sides went on.
    for source <- ["api", "chat"] do
      mark!(c, source, [660.46, 720.46, 780.46, 840.46, 900.46])
      shadow_extend!(sc, source, 900.5)
    end

    assert %{filled: filled} = pass(900.75)
    # Two readings; one minute copied, and three recorded.
    assert filled == 2 + 1 + 1

    assert Enum.filter(times("viewer_samples", c), &(&1 > 300 and &1 < 540.46)) == [
             392.0,
             452.0,
             512.0
           ]

    # Live all along: each reading vouches for itself, never the whole hole.
    assert imported(c, "api") == [{392.0, 392.0}, {452.0, 452.0}, {512.0, 512.0}]

    # The minute 23:08 copied; 23:06 and 23:07 recorded as heard and quiet.
    assert chat(c) == %{480.0 => 3}
    assert imported(c, "chat") == [{360.0, 480.0}]
    # Our own periods are untouched.
    assert native(c, "api") == [{-600.0, 300.0, true}, {540.46, 900.46, true}]

    # A second pass over the same input: nothing copied, recorded or queued.
    before = everything()
    assert %{filled: 0} = pass(900.75)
    assert everything() == before
    assert %{filled: 0} = pass(1500)
    assert everything() == before
  end

  for {source, pad} <- [{"api", 60}, {"subscribers", 300}, {"followers", 900}] do
    test "#{source}: a shadow reading committed late is recovered by a later pass", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      source = unquote(source)
      pad = unquote(pad)
      # Our hole is [60, 119): we vouched up to 60 and resumed at 119.
      covered!(c, source, at(-3 * pad), at(60 - pad))
      covered!(c, source, at(119), at(119 + 3 * pad))
      # The shadow's previous reading, 118.8 - pad (vouching to 118.8), is in.
      shadow_cover!(sc, source, -3 * pad - 1.2, 118.8 - pad)
      reading!(source, sc, ss, 118.8 - pad)

      assert %{filled: 0} = pass(120)
      assert %{filled: 0} = pass(250)
      assert imported(c, source) == []
      assert jobs() == []

      # Its reading at 118.8 lands only now.
      reading!(source, sc, ss, 118.8)
      shadow_extend!(sc, source, 118.8)
      assert %{filled: 1} = pass(300)
      assert 118.8 in times(table(source), c)
      assert imported(c, source) == [{118.8, 118.8}]
      # No rollup reads a subscriber reading.
      assert length(jobs()) == if(source == "subscribers", do: 0, else: 1)
    end
  end

  defp reading!("api", sc, ss, s), do: shadow_sample!(sc, ss, s)
  defp reading!(source, sc, _ss, s), do: shadow_reading!(sc, source, s)

  defp table("api"), do: "viewer_samples"
  defp table("subscribers"), do: "subscriber_samples"
  defp table("followers"), do: "follower_samples"

  describe "a short hole between two of our polls" do
    setup %{c: c, sc: sc} do
      # A failed poll at 61, the next good one at 123: a 3 s hole [120, 123).
      mark!(c, "api", [0, 60])
      mark!(c, "api", [61], false)
      mark!(c, "api", [123, 183, 243])
      shadow_cover!(sc, "api", -600, 600)
      :ok
    end

    test "with no shadow reading in it: nothing copied, recorded or queued", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      for s <- [90, 150], do: shadow_sample!(sc, ss, s)
      assert %{filled: 0} = pass(1000)
      assert times("viewer_samples", c) == []
      assert imported(c, "api") == []
      assert jobs() == []
    end

    test "with one in it: copied, its claim from its own time", %{c: c, sc: sc, ss: ss} do
      shadow_sample!(sc, ss, 121.5)
      assert %{filled: 1} = pass(1000)
      assert times("viewer_samples", c) == [121.5]
      assert imported(c, "api") == [{121.5, 121.5}]
    end
  end

  test "a late poll of ours is no hole, whatever the shadow has", %{c: c, sc: sc, ss: ss} do
    shadow_cover!(sc, "api", -600, 1200)
    shadow_cover!(sc, "subscribers", -600, 1200)
    shadow_sample!(sc, ss, 150)
    shadow_reading!(sc, "subscribers", 650)

    mark!(c, "api", [0, 60])
    mark!(c, "subscribers", [0, 300])
    # Passes before each late poll is made...
    assert %{filled: 0} = pass(185)
    mark!(c, "api", [190])
    for now <- [700, 850], do: assert(%{filled: 0} = pass(now))
    mark!(c, "subscribers", [900])
    # ...which then extends our period over the delay.
    assert native(c, "api") == [{0.0, 190.0, true}]
    assert native(c, "subscribers") == [{0.0, 900.0, true}]
    assert %{filled: 0} = pass(1500)
    assert times("viewer_samples", c) == [] and times("subscriber_samples", c) == []
    assert imported(c, "api") == [] and imported(c, "subscribers") == []
  end

  test "a long poll hole with no reading: the API's recorded whole, other sources nothing", %{
    c: c,
    sc: sc
  } do
    # Offline: the shadow polled and saw no stream.
    OtherSide.query!("UPDATE streams SET ended_at = $1, end_source = 'poll'", [at(-3600)])
    covered!(c, "api", at(-600), at(0))
    covered!(c, "api", at(1200), at(1800))
    covered!(c, "followers", at(-1800), at(-900))
    covered!(c, "followers", at(1800), at(1800))
    shadow_cover!(sc, "api", -600, 1800)
    shadow_cover!(sc, "followers", -1800, 1800)

    assert %{filled: 1} = pass(3000)
    assert imported(c, "api") == [{60.0, 1140.0}]
    assert imported(c, "followers") == []
    assert %{filled: 0} = pass(3300)
  end

  describe "chat" do
    setup %{c: c} do
      # We heard chat until 0 (vouching to 60); an open hole after.
      mark!(c, "chat", Enum.to_list(-600..0//60))
      :ok
    end

    test "a minute cut by the settled cutoff waits for a later pass", %{c: c, sc: sc, ss: ss} do
      shadow_cover!(sc, "chat", -600, 1000)
      shadow_chat!(sc, ss, 240, 4)
      # Settled to 270: minutes 60, 120, 180 only.
      assert %{filled: 1} = pass(510)
      assert imported(c, "chat") == [{60.0, 180.0}]
      assert chat(c) == %{}

      assert %{filled: 2} = pass(600)
      assert chat(c) == %{240.0 => 4}
      assert imported(c, "chat") == [{60.0, 180.0}, {240.0, 300.0}]
    end

    test "a minute the shadow vouches for only in part waits until it vouches for all of it",
         %{c: c, sc: sc} do
      # The shadow vouches to 210: minute 180 only in part.
      shadow_cover!(sc, "chat", -600, 150)
      assert %{filled: 1} = pass(1000)
      assert imported(c, "chat") == [{60.0, 120.0}]

      shadow_extend!(sc, "chat", 600)
      pass(1000)
      assert imported(c, "chat") == [{60.0, 120.0}, {180.0, 600.0}]
    end

    test "our next mark after an import never stretches the imported period", %{c: c, sc: sc} do
      shadow_cover!(sc, "chat", -600, 1000)
      pass(600)
      assert imported(c, "chat") == [{60.0, 300.0}]
      mark!(c, "chat", [330, 390])
      assert imported(c, "chat") == [{60.0, 300.0}]
      assert {330.0, 390.0, true} in native(c, "chat")
    end

    test "a minute we have, even in part, stays ours", %{c: c, sc: sc, ss: ss} do
      shadow_cover!(sc, "chat", -600, 1000)
      shadow_chat!(sc, ss, 60, 5)

      Repo.insert_all("chat_minute_users", [
        %{channel_id: c.id, minute: at(60), user_id: 1, messages: 1}
      ])

      Repo.insert_all("chat_minutes", [
        %{channel_id: c.id, minute: at(60), messages: 1, chatters: 1}
      ])

      pass(1000)
      assert chat(c)[60.0] == 1
      assert [[1, 1]] = Repo.query!("SELECT user_id, messages FROM chat_minute_users").rows
      assert hd(imported(c, "chat")) == {120.0, 120.0 + 9 * 60}
    end

    test "silence recorded, then the shadow's late message is copied", %{c: c, sc: sc, ss: ss} do
      shadow_cover!(sc, "chat", -600, 300)
      assert %{filled: 1} = pass(1000)
      assert imported(c, "chat") == [{60.0, 300.0}]

      shadow_chat!(sc, ss, 120, 2)
      assert %{filled: 1} = pass(1300)
      assert chat(c) == %{120.0 => 2}
      assert imported(c, "chat") == [{60.0, 300.0}]
      assert %{filled: 0} = pass(1600)
      assert chat(c) == %{120.0 => 2}
    end

    test "our journal's backlog holds back recent minutes", %{c: c, sc: sc} do
      shadow_cover!(sc, "chat", -600, 1000)
      backlog = fn -> {:ok, %{depth: 12, oldest_at: at(400), buried: 0}} end
      assert %{filled: 1, journal: %{depth: 12}} = pass(1000, journal: backlog)
      # Settled to 400 - 240 = 160.
      assert imported(c, "chat") == [{60.0, 60.0}]
    end

    test "our journal unavailable: chat waits, even for a closed hole", %{c: c, sc: sc} do
      shadow_cover!(sc, "chat", -600, 3000)
      unavailable = fn -> :unavailable end
      assert %{filled: 0, journal: :unavailable} = pass(3000, journal: unavailable)

      # The period closing it may be another collector's: ours may still
      # hold a minute of the hole, which would count twice.
      mark!(c, "chat", [2000, 2060])
      assert %{filled: 0} = pass(3000, journal: unavailable)
      assert imported(c, "chat") == []
      # Once it answers, both holes are.
      assert %{filled: 2} = pass(3000)
    end
  end

  test "a piece that fails leaves nothing behind, and the others go on", %{c: c, sc: sc, ss: ss} do
    for source <- ["api", "chat"] do
      covered!(c, source, at(-600), at(0))
      shadow_cover!(sc, source, -600, 600)
    end

    shadow_sample!(sc, ss, 90)
    shadow_chat!(sc, ss, 120, 3)

    Repo.query!("""
    CREATE FUNCTION fail_shadow_coverage() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'injected'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER fail_shadow_coverage BEFORE INSERT ON coverage
    FOR EACH ROW WHEN (NEW.collector = 'shadow' AND NEW.source = 'api')
    EXECUTE FUNCTION fail_shadow_coverage()
    """)

    log = capture_log(fn -> pass(1000) end)
    assert log =~ "api of channel #{c.id} not filled" and log =~ "injected"
    # The API's piece rolled back whole...
    assert times("viewer_samples", c) == []
    assert imported(c, "api") == []
    # ...and chat was filled, with its rollups.
    assert chat(c) == %{120.0 => 3}
    assert imported(c, "chat") == [{60.0, 600.0}]
    assert [[%{"from" => _}]] = jobs()
  end

  test "a hole closed while the shadow was read: nothing to fill, no error", %{
    c: c,
    sc: sc,
    ss: ss
  } do
    mark!(c, "api", [0])
    shadow_cover!(sc, "api", 0, 300)
    shadow_sample!(sc, ss, 120)

    # Our polls arrive between the read and the transaction.
    query = fn shadow ->
      fn sql, params ->
        rows = shadow.(sql, params)
        if sql =~ "FROM viewer_samples", do: mark!(c, "api", [60, 120, 180, 240, 300])
        rows
      end
    end

    assert {:ok, %{filled: 0}} =
             Remote.snapshot(
               OtherSide.url(),
               &Backfill.run(query.(&1), now: at(1500), journal: fn -> @empty end)
             )

    assert times("viewer_samples", c) == [] and jobs() == []
  end

  describe "a chat minute is copied whole or not at all" do
    test "the shadow's session cut between two reads: the pass fails, and commits nothing from two snapshots",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      shadow_chat!(sc, ss, 120, 3)

      # Once the minutes are read the session is closed under the pass (by
      # the server here, as idle), and the minute changes on the shadow.
      # Then long enough for a connection that reconnects by itself to be
      # back: its reads would be of a later state, and must not be taken.
      cut = fn shadow ->
        fn sql, params ->
          rows = shadow.(sql, params)

          if sql =~ "FROM chat_minutes m" do
            shadow.("SET LOCAL idle_in_transaction_session_timeout = '100ms'", [])
            OtherSide.query!("UPDATE chat_minute_users SET messages = 5")
            OtherSide.query!("UPDATE chat_minutes SET messages = 5")
            Process.sleep(2_500)
          end

          rows
        end
      end

      assert {:error, _} =
               Remote.snapshot(
                 OtherSide.url(),
                 &Backfill.run(cut.(&1), now: at(1200), journal: fn -> @empty end)
               )

      assert chat(c) == %{} and imported(c, "chat") == [] and jobs() == []
      # The next pass reads the minute as it is now, in one snapshot.
      assert %{filled: 2, failed: 0} = pass(1500)
      assert chat(c) == %{120.0 => 5}
      assert [%{messages: 5}] = rows("chat_minute_users", ["minute"])
    end

    test "a pass handed a connection that isn't in a snapshot doesn't run", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      shadow_chat!(sc, ss, 120, 3)

      assert {:error, %RuntimeError{message: "the shadow isn't being read in one snapshot" <> _}} =
               Remote.with_conn(
                 OtherSide.url(),
                 &Backfill.run(&1, now: at(1200), journal: fn -> @empty end)
               )

      assert chat(c) == %{} and imported(c, "chat") == []
    end

    test "a minute whose chatters' rows don't add up to its totals on the shadow waits until they do",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)

      minute = fn s, messages, chatters, users ->
        OtherSide.query!(
          "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) VALUES ($1, $2, $3, $4, $5)",
          [sc, at(s), ss, messages, chatters]
        )

        for {user, n} <- users,
            do:
              OtherSide.query!(
                "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, $4)",
                [sc, at(s), user, n]
              )
      end

      # Every chatter there, and more messages than the minute's, or fewer.
      minute.(120, 3, 1, [{@user, 5}])
      minute.(180, 3, 1, [{@user, 2}])
      # More chatters than the minute's.
      minute.(240, 3, 1, [{@user, 2}, {@user + 1, 1}])
      # A chatter removed there, whose message the others' leave no room for.
      minute.(300, 3, 2, [{@user, 3}])
      # A chatter removed there, still counted in the totals: whole.
      minute.(360, 7, 3, [{@user, 2}])

      # The whole minute, its period, and the silent minute before the four.
      log = capture_log(fn -> assert %{failed: 0, filled: 3} = pass(1200) end)
      assert log =~ "4 chat minute(s) of channel #{c.id} not copied"
      assert chat(c) == %{360.0 => 7}
      assert [%{messages: 2}] = rows("chat_minute_users", ["minute"])
      # The four are holes still: only the minute copied and the silent ones are vouched for.
      assert imported(c, "chat") == [{60.0, 60.0}, {360.0, 540.0}]
      assert length(jobs()) == 1

      # Nothing changes while they stay so; one that adds up again is copied.
      before = everything()
      assert %{failed: 0, filled: 0} = pass(1500)
      assert everything() == before
      OtherSide.query!("UPDATE chat_minute_users SET messages = 3 WHERE minute = $1", [at(120)])
      assert %{failed: 0, filled: 2} = pass(1800)
      assert chat(c) == %{120.0 => 3, 360.0 => 7}
      assert imported(c, "chat") == [{60.0, 60.0}, {120.0, 120.0}, {360.0, 540.0}]
    end

    test "a minute that was ours when the shadow was read, and isn't any more: not copied without its chatters",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      shadow_chat!(sc, ss, 120, 3)
      shadow_chat!(sc, ss, 180, 3)
      ours = %{minute: at(120), stream_id: nil, users: %{7 => %{messages: 1}}}
      Stats.write_chat(c.id, [ours])

      # Ours goes (a channel's data removed, say) after the shadow's
      # chatters were asked for: those of 180 only.
      {summary, _} =
        counted_pass(1200, fn sql ->
          if sql =~ "FROM chat_minute_users u" do
            for table <- ~w(chat_minute_users chat_minutes),
                do: Repo.query!("DELETE FROM #{table} WHERE channel_id = $1", [c.id])
          end
        end)

      assert %{failed: 0} = summary
      assert chat(c) == %{180.0 => 3}
      # The next pass asks for them.
      assert %{failed: 0} = pass(1500)
      assert chat(c) == %{120.0 => 3, 180.0 => 3}
      assert [%{messages: 3}, %{messages: 3}] = rows("chat_minute_users", ["minute"])
    end
  end

  describe "what a pass reads and writes" do
    # A pass with every query to the shadow counted: {summary, [{sql, rows}]}.
    defp counted_pass(now_s, during \\ nil, opts \\ []) do
      {:ok, log} = Agent.start_link(fn -> [] end)
      before = ours_alone()

      {:ok, summary} =
        Remote.snapshot(OtherSide.url(), fn shadow ->
          query = fn sql, params ->
            rows = shadow.(sql, params)
            Agent.update(log, &[{sql, rows} | &1])
            if during, do: during.(sql)
            rows
          end

          Backfill.run(query, [now: at(now_s), journal: fn -> @empty end] ++ opts)
        end)

      assert ours_alone() == before
      {summary, Enum.reverse(Agent.get(log, & &1))}
    end

    test "a stream we kept seeing live isn't ended by a piece elsewhere", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      # Our holes: [60, 240) (the shadow has a reading in it) and [480, 483)
      # (it has none), which the shadow's second stream, ended at 510, overlaps.
      mark!(c, "api", [0, 240, 300, 360, 420])
      mark!(c, "api", [450], false)
      mark!(c, "api", [483, 543, 603, 663, 723, 783, 843])
      shadow_cover!(sc, "api", 0, 840)
      shadow_sample!(sc, ss, 90)

      OtherSide.query!("UPDATE streams SET ended_at = $1, end_source = 'poll' WHERE id = $2", [
        at(90),
        ss
      ])

      [[second]] =
        OtherSide.query!(
          "INSERT INTO streams (channel_id, started_at, ended_at, end_source) VALUES ($1, $2, $3, 'poll') RETURNING id",
          [sc, at(300), at(510)]
        )

      shadow_sample!(sc, second, 450)
      shadow_sample!(sc, second, 510)

      for t <- [303, 363, 423, 483, 543, 603, 663, 723, 783],
          do: Ops.apply!({:viewer_sample, c.id, at(300), at(t), 100, nil})

      assert %{filled: n} = pass(1500)
      assert n > 0
      assert 90.0 in times("viewer_samples", c)

      assert Repo.query!(
               "SELECT ended_at FROM streams WHERE channel_id = $1 AND started_at = $2",
               [
                 c.id,
                 at(300)
               ]
             ).rows == [[nil]]
    end

    test "a period imported by the first backfill and extended over our own polls", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "api", [0])
      # The first backfill imported [60, 180) (65 and 125), and Coverage.mark
      # then extended that row with our own polls at 240, 300 and 360.
      Repo.query!(
        "INSERT INTO coverage (channel_id, source, from_at, to_at, ok, collector) VALUES ($1, 'api', $2, $3, true, 'shadow')",
        [c.id, at(60), at(360)]
      )

      for t <- [65, 125, 240, 300, 360],
          do: Ops.apply!({:viewer_sample, c.id, at(-7200), at(t), 100, nil})

      mark!(c, "api", [420, 480, 540])
      shadow_cover!(sc, "api", 0, 540)
      for t <- 5..485//60, do: shadow_sample!(sc, ss, t)

      assert %{filled: 1} = pass(1500)
      # 185 was missing; 245, 305 and 365 are our own polls, a few seconds apart.
      assert times("viewer_samples", c) == [65.0, 125.0, 185.0, 240.0, 300.0, 360.0]
      assert imported(c, "api") == [{60.0, 360.0}]
      assert %{filled: 0} = pass(1800)
    end

    test "rows already here without their coverage are recorded, not copied again, and queue nothing",
         %{c: c, sc: sc, ss: ss} do
      for source <- ["api", "chat"] do
        mark!(c, source, [0, 360])
        shadow_cover!(sc, source, 0, 360)
      end

      shadow_sample!(sc, ss, 120)
      shadow_chat!(sc, ss, 120, 3)
      Ops.apply!({:viewer_sample, c.id, at(-7200), at(120), 500, nil})

      Ops.apply!(
        {:chat, c.id,
         [
           %{
             minute: at(120),
             started_at: at(-7200),
             users: %{@user => %{messages: 3, first_at: at(120), last_at: at(179)}}
           }
         ]}
      )

      assert %{filled: 2} = pass(1500)
      assert imported(c, "api") == [{120.0, 120.0}]
      assert imported(c, "chat") == [{60.0, 300.0}]
      assert chat(c) == %{120.0 => 3}
      assert Series.chat(c, at(120), at(180), :raw).messages == [3]
      # A pass's rows, coverage and job are one transaction: these are
      # another writer's, and their rollups with them.
      assert jobs() == []
      assert %{filled: 0} = pass(1800)
    end

    test "thousands of chatters in a pass", %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 420, 840])
      shadow_cover!(sc, "chat", 0, 900)

      OtherSide.query!(
        "INSERT INTO kick_users (id, username, seen_at) SELECT i, 'someone' || i, $1 FROM generate_series(1, 22000) i",
        [at(120)]
      )

      for {s, offset} <- [{60, 0}, {480, 11_000}] do
        OtherSide.query!(
          "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) SELECT $1, $2::timestamptz + i * interval '1 minute', $3, 2200, 2200 FROM generate_series(0, 4) i",
          [sc, at(s), ss]
        )

        OtherSide.query!(
          "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) SELECT $1, $2::timestamptz + (i / 2200) * interval '1 minute', i + 1 + $3::integer, 1 FROM generate_series(0, 10999) i",
          [sc, at(s), offset]
        )
      end

      assert %{filled: n} = pass(1800)
      assert n > 0
      assert Repo.query!("SELECT count(*) FROM kick_users").rows == [[22_000]]
      assert Repo.query!("SELECT sum(messages) FROM chat_minutes").rows == [[22_000]]
    end

    test "another collector's journal (a former leader's) holds the horizon", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "chat", [0])
      mark!(c, "chat", Enum.to_list(360..660//60))
      shadow_cover!(sc, "chat", 0, 660)
      shadow_chat!(sc, ss, 120, 3)

      heartbeat = fn depth, oldest ->
        Repo.query!(
          """
          INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status)
          VALUES ('collector-a', 'standby', 1, now(), now(), $1)
          ON CONFLICT (id) DO UPDATE SET status = EXCLUDED.status
          """,
          [%{"journal" => %{"depth" => depth, "oldest_at" => oldest, "buried" => 0}}]
        )
      end

      # It still holds minute 120, made at 130: nothing at or after it is final.
      heartbeat.(1, at(130))
      assert %{filled: 0} = pass(900)
      assert chat(c) == %{}

      # It replays it, and its journal is empty.
      Ops.apply!(
        {:chat, c.id,
         [
           %{
             minute: at(120),
             started_at: at(-7200),
             users: %{@user => %{messages: 3, first_at: at(121), last_at: at(140)}}
           }
         ]}
      )

      heartbeat.(0, nil)
      assert %{filled: n} = pass(1200)
      assert n > 0
      assert chat(c) == %{120.0 => 3}
      assert Repo.query!("SELECT messages FROM chat_minute_users").rows == [[3]]
    end

    test "a user removed while the shadow is read stays removed", %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 720)
      shadow_chat!(sc, ss, 120, 3)

      {%{filled: _}, _} =
        counted_pass(1500, fn sql ->
          if sql =~ "FROM chat_minute_users", do: Privacy.delete(@user)
        end)

      assert Repo.query!("SELECT kick_user_id FROM removals").rows == [[@user]]
      assert %{filled: 0} = pass(1800)
      # The minute's totals, as a deletion leaves our own; nothing of the user.
      assert chat(c) == %{120.0 => 3}
      assert %{username: nil, chat_minutes: 0, chat_streams: 0} = Privacy.find(@user)
      assert Series.chat(c, at(120), at(180), :raw).messages == [3]
    end

    test "each piece that copied queues one job: its channel, its span, its streams", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      for source <- ["api", "chat", "followers", "subscribers"] do
        covered!(c, source, at(-1800), at(-1200))
        covered!(c, source, at(1020), at(1200))
        shadow_cover!(sc, source, -1800, 1200)
      end

      shadow_sample!(sc, ss, 120)
      shadow_reading!(sc, "followers", 120)
      shadow_reading!(sc, "subscribers", 120)
      shadow_chat!(sc, ss, 120, 3)
      assert %{filled: n} = pass(1800)
      assert n > 0
      id = our_stream(c, -7200)

      job =
        &%{
          "kind" => "rollups",
          "channel_id" => c.id,
          "from" => &1,
          "to" => &2,
          "stream_ids" => &3
        }

      iso = &DateTime.to_iso8601(at(&1))

      assert Enum.sort(for [args] <- jobs(), do: args) ==
               Enum.sort([
                 # A reading: to the end of its own weight (no neighbour of ours).
                 # The reading, and the outlier window either side of it.
                 job.(iso.(120 - 151), iso.(120 + 151), [id]),
                 # Followers read thirty minutes either side; subscribers feed no rollup.
                 job.(iso.(-1680), iso.(1920), []),
                 # A chat minute: itself.
                 job.(iso.(120), iso.(180), [id])
               ])
    end

    test "a pass over holes already filled reads the shadow once a table", %{c: c, sc: sc} do
      start = -150 * 240
      for s <- start..0//240, do: mark!(c, "api", [s])
      shadow_cover!(sc, "api", start, 0)

      OtherSide.query!(
        "UPDATE streams SET started_at = $1, ended_at = $2, end_source = 'poll'",
        [at(start - 1200), at(start - 600)]
      )

      {%{filled: first}, _} = counted_pass(1800)
      assert first == 150

      {%{filled: 0}, queries} = counted_pass(1800)
      # That it is in a snapshot, the channels, the coverage, the API's
      # samples and streams for all 150 holes, the shadow's heartbeat.
      assert length(queries) == 6
      refute Enum.any?(queries, fn {sql, _} -> sql =~ "stream_changes" end)
    end

    test "chat minutes already copied aren't read again", %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [-18_060, 0])
      shadow_cover!(sc, "chat", -18_000, 0)

      OtherSide.query!(
        "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) SELECT $1, $2::timestamptz + i * interval '1 minute', $3, 2, 2 FROM generate_series(-300, -1) i",
        [sc, at(0), ss]
      )

      OtherSide.query!(
        "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) SELECT $1, $2::timestamptz + i * interval '1 minute', u, 1 FROM generate_series(-300, -1) i CROSS JOIN generate_series(1, 2) u",
        [sc, at(0)]
      )

      {%{filled: first}, _} = counted_pass(1800)
      assert first > 300
      {%{filled: 0}, queries} = counted_pass(1800)
      refute Enum.any?(queries, fn {sql, _} -> sql =~ "FROM chat_minute_users" end)
    end

    test "a chat hole of more chatters' rows than a piece takes is copied oldest first, pass after pass",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      for s <- [120, 180, 240, 300], do: shadow_chat!(sc, ss, s, 3)

      assert %{failed: 0, filled: 4} = pass(1200, chat_rows: 2)
      assert chat(c) == %{120.0 => 3, 180.0 => 3}
      # Nothing vouches for the minutes left for later.
      assert imported(c, "chat") == [{60.0, 180.0}, {360.0, 540.0}]

      assert %{failed: 0, filled: 3} = pass(1500, chat_rows: 2)
      assert chat(c) == %{120.0 => 3, 180.0 => 3, 240.0 => 3, 300.0 => 3}
      assert imported(c, "chat") == [{60.0, 180.0}, {240.0, 300.0}, {360.0, 540.0}]
      assert length(jobs()) == 2

      before = everything()
      assert %{failed: 0, filled: 0} = pass(1800, chat_rows: 2)
      assert everything() == before
    end

    test "a minute waiting for its stream isn't asked for its chatters, and doesn't hold back the others",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      shadow_chat!(sc, shadow_stream!(sc, 70, 250), 120, 3)
      shadow_chat!(sc, ss, 300, 3)

      # A piece of one row: not the older minute's, which can't be copied.
      {summary, queries} = counted_pass(1200, nil, chat_rows: 1)
      assert %{failed: 0, skipped: 1} = summary
      assert chat(c) == %{300.0 => 3}

      assert [[minute | _]] =
               for(
                 {sql, rows} <- queries,
                 sql =~ "FROM chat_minute_users u",
                 row <- rows,
                 do: row
               )

      assert secs(minute) == 300.0
    end
  end

  describe "claims, journals and rollups" do
    for {source, table, pad} <- [
          {"api", "viewer_samples", 60},
          {"subscribers", "subscriber_samples", 300},
          {"followers", "follower_samples", 900}
        ] do
      test "#{source}: a reading whose claim overlaps the one before still covers the rest of its own",
           %{c: c, sc: sc, ss: ss} do
        pad = unquote(pad)
        mark!(c, unquote(source), [0, 4 * pad])
        shadow_cover!(sc, unquote(source), pad, 3 * pad)
        for s <- [pad, 2 * pad - 1], do: reading!(unquote(source), sc, ss, s)

        # The second settles a pass later.
        pass(2 * pad + 120)
        assert imported(c, unquote(source)) == [{pad * 1.0, pad * 1.0}]
        pass(4 * pad + 200)
        assert %{filled: 0} = pass(4 * pad + 200)
        assert times(unquote(table), c) == [pad * 1.0, 2 * pad - 1.0]

        assert imported(c, unquote(source)) == [
                 {pad * 1.0, pad * 1.0},
                 {2 * pad - 1.0, 2 * pad - 1.0}
               ]
      end
    end

    test "polls a minute apart less a second, settled on two passes, cover what they claim", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "api", [0, 540])
      shadow_cover!(sc, "api", 0, 540)
      for t <- [120, 179], do: shadow_sample!(sc, ss, t)
      pass(300)
      pass(600)
      assert %{filled: 0} = pass(900)
      assert times("viewer_samples", c) == [120.0, 179.0]
      assert Series.covered_fraction(c.id, "api", at(180), at(239)) == 1.0
    end

    test "a quiet minute takes the shadow's late count, its removed chatters left out", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      pass(900)
      assert Series.chat(c, at(120), at(180), :raw).messages == [0]
      Privacy.delete(@user)
      shadow_chat!(sc, ss, 120, 3)
      pass(1200)
      assert %{filled: 0} = pass(1500)
      assert Privacy.find(@user).chat_minutes == 0
      assert Series.chat(c, at(120), at(180), :raw).messages == [3]
    end

    test "another stream's only reading isn't the same poll as ours", %{c: c, sc: sc, ss: ss} do
      mark!(c, "api", [0, 480])

      Repo.query!(
        "INSERT INTO coverage (channel_id, source, from_at, to_at, ok, collector) VALUES ($1, 'api', $2, $3, true, 'shadow')",
        [c.id, at(60), at(240)]
      )

      first = stream!(c, at(-3600), at(245))
      samples!(c, first, [{at(240), 100}])
      # The next stream, which we have too.
      stream!(c, at(250), at(260))
      shadow_cover!(sc, "api", 0, 480)

      OtherSide.query!(
        "UPDATE streams SET started_at = $1, ended_at = $2, end_source = 'poll' WHERE id = $3",
        [at(250), at(260), ss]
      )

      shadow_sample!(sc, ss, 260, 50)
      pass(900)
      assert %{filled: 0} = pass(1200)
      assert times("viewer_samples", c) == [240.0, 260.0]
    end

    test "rollups reach the hour before a reading whose neighbour it flags", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      [[id]] = Repo.query!("SELECT id FROM streams WHERE channel_id = $1", [c.id]).rows
      mark!(c, "api", [-130, -70, 240])
      samples!(c, id, [{at(-130), 100}, {at(-70), 900}, {at(240), 100}])
      shadow_cover!(sc, "api", -100, 240)
      shadow_sample!(sc, ss, 10, 100)

      peak = fn ->
        Repo.query!("SELECT peak_viewers FROM hourly_stats WHERE channel_id = $1 AND hour = $2", [
          c.id,
          at(-3600)
        ]).rows
      end

      Rollups.hourly(at(-3600), at(240))
      assert peak.() == [[900]]
      pass(900)
      run_jobs!()

      assert Repo.query!("SELECT reason FROM viewer_flags WHERE observed_at = $1", [at(-70)]).rows ==
               [["spike"]]

      assert peak.() == [[100]]
    end

    test "rollups count a reading at the stream's end", %{c: c, sc: sc, ss: ss} do
      Repo.query!("UPDATE streams SET ended_at = $1, end_source = 'poll'", [at(120)])
      [[id]] = Repo.query!("SELECT id FROM streams").rows
      mark!(c, "api", [0, 480])
      shadow_cover!(sc, "api", 0, 480)

      OtherSide.query!("UPDATE streams SET ended_at = $1, end_source = 'poll' WHERE id = $2", [
        at(120),
        ss
      ])

      shadow_sample!(sc, ss, 120)
      Rollups.stream_stats(id)
      pass(900)
      run_jobs!()

      assert Repo.query!("SELECT samples FROM stream_stats WHERE stream_id = $1", [id]).rows == [
               [1]
             ]
    end

    test "rollups read a follower reading thirty minutes before a stream", %{c: c, sc: sc} do
      id = stream!(c, at(2700), at(4100))
      mark!(c, "followers", [0, 3600])
      shadow_cover!(sc, "followers", 0, 3600)
      shadow_reading!(sc, "followers", 900)
      Rollups.stream_stats(id)
      pass(4500)
      run_jobs!()

      assert Repo.query!("SELECT followers_start FROM stream_stats WHERE stream_id = $1", [id]).rows ==
               [[1000]]
    end

    test "our own journal unknown: chat waits, whatever the other heartbeats say", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 660)
      shadow_chat!(sc, ss, 120, 3)

      Repo.query!(
        "INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status) VALUES ('collector-a', 'standby', 1, now(), now(), $1)",
        [%{"journal" => %{"depth" => 0, "oldest_at" => nil, "buried" => 0}}]
      )

      pass(1200, journal: fn -> :unavailable end)
      assert chat(c) == %{}
    end

    # Another collector's heartbeat row: `age` seconds old, `depth` writes
    # waiting since `oldest`, or its journal unknown.
    defp heartbeat!(id, age, journal) do
      Repo.query!(
        """
        INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status)
        VALUES ($1, 'standby', 1, now() - interval '6 days', now() - $2::int * interval '1 second', $3)
        ON CONFLICT (id) DO UPDATE SET heartbeat_at = EXCLUDED.heartbeat_at, status = EXCLUDED.status
        """,
        [id, age, %{"journal" => journal}]
      )
    end

    # A former leader's journal, holding a chat minute made at `made_s`:
    # the minute two hours ago (heartbeats are against the real clock).
    for {name, beat} <- [
          {"pending at its last heartbeat", :pending},
          {"made since its last heartbeat, three hours ago", :since},
          {"unknown at its last heartbeat", :unknown}
        ] do
      @tag :tmp_dir
      test "another collector's write #{name} holds chat back, then its replay counts once", %{
        c: c,
        sc: sc,
        ss: ss,
        tmp_dir: dir
      } do
        now = div(DateTime.diff(DateTime.utc_now(), @base), 60) * 60
        m = now - 7200
        path = Path.join(dir, "before_handoff.sqlite")
        j = start_supervised!({Journal, name: :before_handoff, path: path})

        minute = %{
          minute: at(m),
          started_at: at(-7200),
          users: %{@user => %{messages: 3, first_at: at(m + 1), last_at: at(m + 21)}}
        }

        :ok =
          Journal.append_to(
            j,
            [{:chat, c.id, [minute]}, {:coverage, [c.id], "chat", true, at(m), 150}],
            1
          )

        stop_supervised!(Journal)
        # Made when the minute ended, not now.
        made_at = at(m + 70)
        {:ok, db} = Exqlite.Sqlite3.open(path)

        :ok =
          Exqlite.Sqlite3.execute(
            db,
            "UPDATE ops SET made_at = #{DateTime.to_unix(made_at, :microsecond)}"
          )

        :ok = Exqlite.Sqlite3.close(db)
        start_supervised!({Journal, name: :before_handoff, path: path})

        case unquote(beat) do
          :pending ->
            heartbeat!("collector-a", 1, %{"depth" => 1, "oldest_at" => made_at})

          :since ->
            heartbeat!("collector-a", 3 * 3600, %{"depth" => 0, "oldest_at" => nil})

          :unknown ->
            heartbeat!("collector-a", 1, %{
              "depth" => 0,
              "oldest_at" => nil,
              "unavailable" => true
            })
        end

        mark!(c, "chat", [m - 120, m + 480])
        shadow_cover!(sc, "chat", m - 120, m + 540)
        shadow_chat!(sc, ss, m, 3)
        pass(now)
        assert chat(c) == %{}

        # It comes back and replays its journal: the minute is its own.
        Repo.query!(
          "INSERT INTO collector_terms (name, epoch, holder, started_at) VALUES ('replay', 2, 'b', now())"
        )

        writer =
          start_supervised!(
            {Writer,
             [name: :writer_a, journal: :before_handoff, lease: "replay", shutdown_drain_ms: 0]}
          )

        assert :ok = Writer.drain(writer)
        heartbeat!("collector-a", 1, %{"depth" => 0, "oldest_at" => nil})
        pass(now + 300)
        assert chat(c) == %{(m * 1.0) => 3}
        assert Repo.query!("SELECT messages FROM chat_minute_users").rows == [[3]]
        assert Repo.query!("SELECT messages FROM chat_stream_users").rows == [[3]]
      end
    end

    test "a collector unheard of for a day, or the shadow's row, doesn't hold chat back", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      heartbeat!("collector-a", 86_401, %{"depth" => 1, "oldest_at" => at(60)})
      heartbeat!("shadow", 1, %{"depth" => 1, "oldest_at" => at(60)})
      Repo.query!("UPDATE collector_nodes SET state = 'shadow' WHERE id = 'shadow'")
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      shadow_chat!(sc, ss, 120, 3)
      pass(900)
      assert chat(c) == %{120.0 => 3}
    end

    test "a source failing pass after pass is counted, logged and kept on the shadow's row", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      OtherSide.query!(
        "INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status) VALUES ('shadow-a', 'leader', 1, now(), now(), '{}')"
      )

      for source <- ["api", "chat"] do
        mark!(c, source, [0, 600])
        shadow_cover!(sc, source, 0, 600)
      end

      shadow_sample!(sc, ss, 120)
      shadow_chat!(sc, ss, 120, 3)

      Repo.query!(
        "CREATE FUNCTION fail_users() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no users today'; END $$"
      )

      Repo.query!(
        "CREATE TRIGGER fail_users BEFORE INSERT ON kick_users FOR EACH STATEMENT EXECUTE FUNCTION fail_users()"
      )

      failing = fn ->
        Repo.query!(
          "SELECT status->'last_backfill'->>'failed', status->'last_backfill'->>'failing_since' FROM collector_nodes WHERE id = 'shadow'"
        ).rows
      end

      log = capture_log(fn -> assert %{failed: 1} = pass(900) end)
      assert log =~ "[error]" and log =~ "chat of channel #{c.id}" and log =~ "no users today"
      # The other sources go on.
      assert times("viewer_samples", c) == [120.0]
      [["1", since]] = failing.()
      assert %{failed: 1} = pass(1200)
      assert failing.() == [["1", since]]

      assert [%{backfill_failing_since: %DateTime{}}] =
               Enum.filter(KickTracker.Alerts.collectors(), &(&1.id == "shadow"))

      Repo.query!("DROP TRIGGER fail_users ON kick_users")
      assert %{failed: 0} = pass(1500)
      assert chat(c) == %{120.0 => 3}
      assert failing.() == [["0", nil]]
    end
  end

  describe "streams are our collection's alone" do
    defp shadow_stream!(sc, start, finish) do
      [[id]] =
        OtherSide.query!(
          "INSERT INTO streams (channel_id, started_at, ended_at, end_source) VALUES ($1, $2, $3, $4) RETURNING id",
          [sc, at(start), finish && at(finish), finish && "poll"]
        )

      id
    end

    defp streams(c) do
      for [a, b, source] <-
            Repo.query!(
              "SELECT started_at, ended_at, end_source FROM streams WHERE channel_id = $1 ORDER BY started_at",
              [c.id]
            ).rows,
          do: [secs(a), b && secs(b), source]
    end

    defp live(c), do: for(%{channel_id: id} = s <- Reports.live_now(), id == c.id, do: s)

    test "a chat minute of a stream we lack waits for it, and makes none", %{c: c, sc: sc} do
      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      s2 = shadow_stream!(sc, 70, 250)
      shadow_chat!(sc, s2, 120, 3)

      # One the shadow counts in no stream is copied with none.
      OtherSide.query!(
        "INSERT INTO chat_minutes (channel_id, minute, messages, chatters) VALUES ($1, $2, 2, 1)",
        [sc, at(300)]
      )

      assert %{filled: 3, skipped: 1} = pass(900)
      assert %{filled: 0, skipped: 1} = pass(1200)
      assert streams(c) == [[-7200.0, nil, nil]]
      assert chat(c) == %{300.0 => 2}
      # Nothing vouches for the minute that waits.
      assert imported(c, "chat") == [{60.0, 60.0}, {180.0, 540.0}]

      # Once the stream is ours, the minute joins it.
      id = stream!(c, at(70), at(250))
      assert %{filled: 2, skipped: 0} = pass(1500)
      assert chat(c) == %{120.0 => 3, 300.0 => 2}
      assert imported(c, "chat") == [{60.0, 60.0}, {120.0, 120.0}, {180.0, 540.0}]

      assert Repo.query!("SELECT stream_id FROM chat_minutes WHERE minute = $1", [at(120)]).rows ==
               [[id]]

      assert Repo.query!("SELECT stream_id, messages FROM chat_stream_users").rows == [[id, 3]]
      assert [[%{"stream_ids" => [^id]}]] = Enum.take(jobs(), -1)
    end

    test "a stream the shadow has and we lack: its readings and minutes wait for ours", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      OtherSide.query!(
        "INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status) VALUES ('shadow-a', 'leader', 1, now(), now(), '{}')"
      )

      # Ours ended before the outage, by our own polls; the shadow's copy too.
      Stats.apply_stream(c.id, {:close, at(-7200), at(0), :poll})
      ended!(ss, 0)

      for source <- ["api", "chat"] do
        mark!(c, source, [0, 600])
        shadow_cover!(sc, source, 0, 720)
      end

      # A whole stream inside our hole, with a title change.
      s2 = shadow_stream!(sc, 90, 240)
      for s <- [120, 180, 240], do: shadow_sample!(sc, s2, s)
      shadow_chat!(sc, s2, 120, 3)

      OtherSide.query!(
        "INSERT INTO stream_changes (stream_id, occurred_at, field, new_value, source) VALUES ($1, $2, 'title', 'sample title', 'poll')",
        [s2, at(100)]
      )

      log = capture_log(fn -> assert %{filled: 4, skipped: 4} = pass(1290) end)
      assert log =~ "4 of the shadow's readings and chat minutes not copied"
      # Nothing of that stream is here, and nothing vouches for its time.
      assert times("viewer_samples", c) == [] and chat(c) == %{}
      assert streams(c) == [[-7200.0, 0.0, "poll"]]
      assert Repo.query!("SELECT count(*) FROM stream_changes").rows == [[0]]
      assert live(c) == []
      # Offline as the shadow saw, from a cadence after the stream's last
      # reading: what that reading says of [240, 300) waits with it. Quiet
      # around the minute that waits.
      assert imported(c, "api") == [{300.0, 540.0}]
      assert Series.covered_fraction(c.id, "api", at(240), at(300)) == 0.0
      assert imported(c, "chat") == [{60.0, 60.0}, {180.0, 540.0}, {660.0, 720.0}]
      assert jobs() == []

      # Pass after pass the same, and said once.
      before = everything()
      log = capture_log(fn -> assert %{filled: 0, skipped: 4} = pass(1590) end)
      refute log =~ "not copied"
      assert everything() == before

      # Kick's end event reaches us (spooled, or replayed): the stream is ours now.
      Stats.apply_stream(c.id, {:close, at(90), at(240), :event})
      id = our_stream(c, 90)
      assert %{filled: 5, skipped: 0} = pass(1890)
      assert times("viewer_samples", c) == [120.0, 180.0, 240.0]
      assert Repo.query!("SELECT DISTINCT stream_id FROM viewer_samples").rows == [[id]]
      assert chat(c) == %{120.0 => 3}
      assert Repo.query!("SELECT stream_id FROM chat_minutes").rows == [[id]]

      assert imported(c, "api") == [
               {120.0, 120.0},
               {180.0, 180.0},
               {240.0, 240.0},
               {300.0, 540.0}
             ]

      assert Series.covered_fraction(c.id, "api", at(120), at(600)) == 1.0
      assert streams(c) == [[-7200.0, 0.0, "poll"], [90.0, 240.0, "event"]]
      assert Repo.query!("SELECT count(*) FROM stream_changes").rows == [[0]]
      assert live(c) == []
      assert [[%{"stream_ids" => [^id]}], [%{"stream_ids" => [^id]}]] = jobs()

      before = everything()
      assert %{filled: 0, skipped: 0} = pass(2190)
      assert everything() == before
    end

    test "a stream the shadow ended on a poll: the cadence after its last reading waits with the reading",
         %{c: c, sc: sc, ss: ss} do
      Stats.apply_stream(c.id, {:close, at(-7200), at(0), :poll})
      ended!(ss, 0)
      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 720)
      # Seen live at 120 and gone at the next poll: the shadow ends the
      # stream at its last reading. We have no such stream.
      s2 = shadow_stream!(sc, 90, 120)
      shadow_sample!(sc, s2, 120)

      assert %{filled: 1, skipped: 1} = pass(1290)
      assert times("viewer_samples", c) == []
      # Offline from 180 on: the reading speaks for [120, 180), and isn't here.
      assert imported(c, "api") == [{180.0, 540.0}]
      assert Series.covered_fraction(c.id, "api", at(120), at(180)) == 0.0
      assert Series.covered_fraction(c.id, "api", at(180), at(600)) == 1.0

      before = everything()
      assert %{filled: 0, skipped: 1} = pass(1590)
      assert everything() == before

      # The stream is ours: its reading comes, with its own claim.
      Stats.apply_stream(c.id, {:close, at(90), at(120), :event})
      assert %{filled: 1, skipped: 0} = pass(1890)
      assert times("viewer_samples", c) == [120.0]
      assert imported(c, "api") == [{120.0, 120.0}, {180.0, 540.0}]
      assert Series.covered_fraction(c.id, "api", at(120), at(600)) == 1.0
    end

    test "a reading in the cadence before our hole: the hole's first seconds aren't offline",
         %{c: c, sc: sc, ss: ss} do
      # We polled at 0 (vouching to 60) and again from 600; the shadow saw
      # the channel live at 30 and gone at 90, ending the stream at 30.
      Stats.apply_stream(c.id, {:close, at(-7200), at(0), :poll})
      ended!(ss, 30)
      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 720)
      shadow_sample!(sc, ss, 30)

      assert %{filled: 1, skipped: 0} = pass(1290)
      # The reading is in our own time and is never copied; what it says
      # of [60, 90) isn't "offline".
      assert times("viewer_samples", c) == []
      assert imported(c, "api") == [{90.0, 540.0}]
      assert Series.covered_fraction(c.id, "api", at(60), at(90)) == 0.0
    end

    @tag :tmp_dir
    test "a former leader's journal replayed between passes: its stream as it made it, never live again",
         %{c: c, sc: sc, ss: ss, tmp_dir: dir} do
      Stats.apply_stream(c.id, {:close, at(-7200), at(0), :poll})
      ended!(ss, 0)
      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 600)
      # The shadow saw a stream from 300 to 420.
      s2 = shadow_stream!(sc, 300, 420)
      for s <- [360, 420], do: shadow_sample!(sc, s2, s)

      # The leader before us saw it open and polled it once, then lost the
      # database: those writes wait in its journal.
      path = Path.join(dir, "before_handoff.sqlite")
      j = start_supervised!({Journal, name: :before_handoff, path: path})

      :ok =
        Journal.append_to(
          j,
          [
            {:stream, c.id, {:open, at(300)}},
            {:viewer_sample, c.id, at(300), at(330), 100, nil},
            {:stream, c.id, {:close, at(300), at(330), :poll}}
          ],
          1
        )

      # Made when it polled, before we took over.
      stop_supervised!(Journal)
      {:ok, db} = Exqlite.Sqlite3.open(path)

      :ok =
        Exqlite.Sqlite3.execute(
          db,
          "UPDATE ops SET made_at = #{DateTime.to_unix(at(331), :microsecond)}"
        )

      :ok = Exqlite.Sqlite3.close(db)
      start_supervised!({Journal, name: :before_handoff, path: path})

      assert %{skipped: 2} = pass(900)
      assert streams(c) == [[-7200.0, 0.0, "poll"]]

      # It comes back and replays its journal.
      Repo.query!(
        "INSERT INTO collector_terms (name, epoch, holder, started_at) VALUES ('replay', 2, 'b', now())"
      )

      writer =
        start_supervised!(
          {Writer,
           [name: :writer_a, journal: :before_handoff, lease: "replay", shutdown_drain_ms: 0]}
        )

      assert :ok = Writer.drain(writer)
      ours = [[-7200.0, 0.0, "poll"], [300.0, 330.0, "poll"]]
      assert streams(c) == ours

      # The shadow's readings join the stream as the journal made it.
      assert %{skipped: 0, filled: n} = pass(1200)
      assert n >= 2
      assert times("viewer_samples", c) == [330.0, 360.0, 420.0]
      assert streams(c) == ours
      assert live(c) == []
      # Replayed again (a journal applies at least once): nothing changes.
      before = everything()
      Ops.apply!({:stream, c.id, {:open, at(300)}})
      assert %{filled: 0} = pass(1500)
      assert everything() == before
    end

    test "the shadow lost while a pass reads it: what was copied has its job, the rest the next pass",
         %{c: c, sc: sc, ss: ss} do
      for source <- ["api", "chat"] do
        mark!(c, source, [0, 600])
        shadow_cover!(sc, source, 0, 600)
      end

      shadow_sample!(sc, ss, 120)
      shadow_chat!(sc, ss, 180, 3)
      id = our_stream(c, -7200)

      before = ours_alone()

      assert {:error, %RuntimeError{message: "connection lost"}} =
               Remote.snapshot(OtherSide.url(), fn shadow ->
                 Backfill.run(
                   fn sql, params ->
                     if sql =~ "FROM chat_minutes m", do: raise("connection lost")
                     shadow.(sql, params)
                   end,
                   now: at(900),
                   journal: fn -> @empty end
                 )
               end)

      assert ours_alone() == before
      # The reading is here with its coverage, and with them its job.
      assert times("viewer_samples", c) == [120.0]
      assert imported(c, "api") == [{120.0, 120.0}]
      assert [[%{"channel_id" => channel_id, "stream_ids" => [^id]}]] = jobs()
      assert channel_id == c.id
      assert chat(c) == %{}

      # The next pass has nothing left of the first piece, and does the other.
      assert %{filled: 2, failed: 0} = pass(1200)
      assert chat(c) == %{180.0 => 3}
      assert [_, [%{"stream_ids" => [^id]}]] = jobs()
      run_jobs!()

      assert [[1, 500, 3]] =
               Repo.query!(
                 "SELECT samples, peak_viewers, messages FROM stream_stats WHERE stream_id = $1",
                 [id]
               ).rows

      before = everything()
      assert %{filled: 0} = pass(1500)
      assert everything() == before
    end

    test "a rollup job that can't be queued: nothing is copied without it, and the next pass copies",
         %{c: c, sc: sc, ss: ss} do
      for source <- ["api", "followers", "chat"] do
        mark!(c, source, [0, 3600])
        shadow_cover!(sc, source, 0, 3600)
      end

      shadow_sample!(sc, ss, 120)
      shadow_reading!(sc, "followers", 900)
      shadow_chat!(sc, ss, 180, 3)

      Repo.query!(
        "CREATE FUNCTION fail_jobs() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no jobs today'; END $$"
      )

      Repo.query!(
        "CREATE TRIGGER fail_jobs BEFORE INSERT ON oban_jobs FOR EACH ROW WHEN (NEW.worker = 'KickTracker.Workers.Reprocess') EXECUTE FUNCTION fail_jobs()"
      )

      before = everything()
      log = capture_log(fn -> assert %{filled: 0, failed: 3} = pass(4500) end)
      assert log =~ "no jobs today"
      # Each piece is one transaction: no row, no period, no job.
      assert everything() == before

      Repo.query!("DROP TRIGGER fail_jobs ON oban_jobs")
      assert %{failed: 0, filled: filled} = pass(4800)
      assert filled > 0
      assert times("viewer_samples", c) == [120.0]
      assert times("follower_samples", c) == [900.0]
      assert chat(c) == %{180.0 => 3}
      assert length(jobs()) == 3
    end

    test "a rollup job its node died under is queued again by the next run, and rebuilds",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 600)
      for s <- [60, 120, 180], do: shadow_sample!(sc, ss, s, 100)
      assert %{filled: 3} = pass(900)

      # Someone else's job of the same worker, in its own queue: not ours to judge.
      Oban.insert!(
        Reprocess.new(%{
          "kind" => "rollups",
          "from" => DateTime.to_iso8601(at(0)),
          "to" => DateTime.to_iso8601(at(600))
        })
      )

      ours = fn ->
        Repo.query!("SELECT state, attempt, max_attempts FROM oban_jobs WHERE queue = 'backfill'").rows
      end

      assert ours.() == [["available", 0, 20]]

      # Oban had every job executing when its node died, `ago` seconds back.
      die = fn attempt, ago ->
        Repo.query!(
          "UPDATE oban_jobs SET state = 'executing', attempt = LEAST($1, max_attempts), attempted_at = $2",
          [attempt, NaiveDateTime.add(NaiveDateTime.utc_now(), -ago)]
        )
      end

      # Within the two hours a job may take, and the hour after, it may be
      # running still.
      die.(1, 3 * 3600 - 60)
      assert :ok = Backfill.perform(%Oban.Job{})
      assert ours.() == [["executing", 1, 20]]

      # Past that it isn't: queued again, and where that was its last
      # attempt, with one more.
      die.(20, 3 * 3600 + 60)
      assert capture_log(fn -> assert :ok = Backfill.perform(%Oban.Job{}) end) =~ "queued again"
      assert ours.() == [["available", 20, 21]]

      assert Repo.query!("SELECT state FROM oban_jobs WHERE queue = 'kick'").rows ==
               [["executing"]]

      # Oban takes it, and what was copied is in its stream's figures.
      stats = fn ->
        Repo.query!("SELECT samples FROM stream_stats WHERE stream_id = $1", [
          our_stream(c, -7200)
        ]).rows
      end

      assert stats.() != [[3]]
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :backfill)
      assert stats.() == [[3]]
    end

    test "the rollup jobs wait in a queue of their own, which a build before it doesn't run",
         %{c: c, sc: sc, ss: ss} do
      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 600)
      for s <- [60, 120, 180], do: shadow_sample!(sc, ss, s, 100)
      assert %{filled: 3} = pass(900)
      assert Repo.query!("SELECT queue, max_attempts FROM oban_jobs").rows == [["backfill", 20]]

      stats = fn -> Repo.query!("SELECT samples FROM stream_stats").rows end
      queues = Keyword.keys(Application.fetch_env!(:kick_tracker, Oban)[:queues])
      # The leading collector runs every queue configured (`Collector.Leader`).
      assert :backfill in queues

      # A build that doesn't have the queue (its `Reprocess` would rebuild
      # every channel for a job that names one) runs the others: the job waits.
      for queue <- queues -- [:backfill],
          do: assert(%{success: 0, failure: 0} = Oban.drain_queue(queue: queue))

      assert stats.() == []
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :backfill)
      assert stats.() == [[3]]
    end

    test "readings copied past our own end of a stream: its statistics and the hours agree",
         %{c: c, sc: sc, ss: ss} do
      # We saw it last at -4000 and called it over; the shadow saw it an
      # hour later still, with a glitch at 180.
      id = our_stream(c, -7200)
      samples!(c, id, [{at(-4060), 100}, {at(-4000), 100}])
      Stats.apply_stream(c.id, {:close, at(-7200), at(-4000), :poll})
      Rollups.hourly(at(-7200), at(-3600))
      Rollups.stream_stats(id)

      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 600)
      for s <- [60, 120, 240, 300], do: shadow_sample!(sc, ss, s, 100)
      shadow_sample!(sc, ss, 180, 5000)

      assert %{filled: 5} = pass(900)
      assert streams(c) == [[-7200.0, -4000.0, "poll"]]
      assert [[%{"stream_ids" => [^id]}]] = jobs()
      run_jobs!()

      [[samples, peak, hours]] =
        Repo.query!(
          "SELECT samples, peak_viewers, hours_watched FROM stream_stats WHERE stream_id = $1",
          [id]
        ).rows

      [[hourly_samples, hourly_peak, hourly_hours]] =
        Repo.query!(
          "SELECT sum(samples)::int, max(peak_viewers), sum(hours_watched) FROM hourly_stats WHERE channel_id = $1",
          [c.id]
        ).rows

      assert {samples, peak} == {7, 100}
      assert {hourly_samples, hourly_peak} == {7, 100}
      assert_in_delta hours, hourly_hours, 1.0e-9

      assert Repo.query!(
               "SELECT extract(epoch from observed_at - $1::timestamptz)::float FROM viewer_flags",
               [at(0)]
             ).rows == [[180.0]]
    end

    test "a category the shadow's reading names is added where we lack it, never rewritten", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 600)

      OtherSide.query!(
        "INSERT INTO categories (id, name, first_seen_at, updated_at) VALUES (15, 'their name', $1, $1), (16, 'new here', $1, $1)",
        [at(-100)]
      )

      for {s, category} <- [{120, 15}, {180, 16}] do
        OtherSide.query!(
          "INSERT INTO viewer_samples (channel_id, observed_at, stream_id, viewers, category_id) VALUES ($1, $2, $3, 100, $4)",
          [sc, at(s), ss, category]
        )
      end

      Repo.query!(
        "INSERT INTO categories (id, name, first_seen_at, updated_at) VALUES (15, 'our name', now(), now())"
      )

      category = fn ->
        Repo.query!("SELECT ctid::text, xmin::text, id, name FROM categories WHERE id = 15").rows
      end

      ours = category.()
      assert %{filled: 2} = pass(900)
      assert category.() == ours
      assert Repo.query!("SELECT name FROM categories WHERE id = 16").rows == [["new here"]]

      assert Repo.query!("SELECT category_id FROM viewer_samples ORDER BY observed_at").rows ==
               [[15], [16]]
    end

    test "a reading next to a year-old stream queues its own hours, not the year", %{
      c: c,
      sc: sc
    } do
      mark!(c, "api", [0, 240])
      shadow_cover!(sc, "api", 60, 180)
      s2 = shadow_stream!(sc, 100, 120)
      shadow_sample!(sc, s2, 120)
      id = stream!(c, at(100), at(120))
      year = -365 * 86_400
      prior = stream!(c, at(year), at(year + 60))
      samples!(c, prior, [{at(year + 30), 70}])
      pass(900)
      assert [[%{"from" => from, "to" => to, "stream_ids" => [^id]}]] = jobs()

      assert {from, to} ==
               {DateTime.to_iso8601(at(120 - 151)), DateTime.to_iso8601(at(120 + 151))}
    end

    test "only a channel whose rows were copied gets a rollup job", %{c: c, sc: sc, ss: ss} do
      for i <- 1..5 do
        main = channel!(kick_user_id: 7_200_000 + i)

        [[shadow_id]] =
          OtherSide.query!(
            "INSERT INTO channels (kick_user_id, slug, timezone, tracked_since, active, public, inserted_at, updated_at) VALUES ($1, $2, 'Etc/UTC', now(), true, true, now(), now()) RETURNING id",
            [7_200_000 + i, "somestreamer#{i}"]
          )

        # Silence the shadow heard: recorded, with nothing to roll up.
        shadow_cover!(shadow_id, "chat", 0, 300)
        mark!(main, "chat", [0, 360])
      end

      mark!(c, "api", [0, 600])
      shadow_cover!(sc, "api", 0, 600)
      shadow_sample!(sc, ss, 120)
      assert %{filled: 6} = pass(1500)
      assert [[%{"channel_id" => id}]] = jobs()
      assert id == c.id
    end

    test "a pass held back by another collector's unknown journal says so and keeps the failure count",
         %{c: c, sc: sc, ss: ss} do
      OtherSide.query!(
        "INSERT INTO collector_nodes (id, state, epoch, started_at, heartbeat_at, status) VALUES ('shadow-a', 'leader', 1, now(), now(), '{}')"
      )

      mark!(c, "chat", [0, 600])
      shadow_cover!(sc, "chat", 0, 600)
      shadow_chat!(sc, ss, 120, 3)

      Repo.query!(
        "CREATE FUNCTION fail_users() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'no users today'; END $$"
      )

      Repo.query!(
        "CREATE TRIGGER fail_users BEFORE INSERT ON kick_users FOR EACH STATEMENT EXECUTE FUNCTION fail_users()"
      )

      last = fn ->
        hd(
          hd(
            Repo.query!("SELECT status->'last_backfill' FROM collector_nodes WHERE id = 'shadow'").rows
          )
        )
      end

      assert %{failed: 1, blocked: []} = pass(900)
      assert %{"failed_passes" => 1, "failing_since" => since} = last.()
      Repo.query!("DROP TRIGGER fail_users ON kick_users")

      heartbeat!("collector-b", 0, %{"unavailable" => true})
      assert %{failed: 0, filled: 0, blocked: ["collector-b"]} = pass(1200)

      assert %{
               "failed_passes" => 1,
               "failing_since" => ^since,
               "blocked" => ["collector-b"],
               "blocked_since" => blocked_since
             } = last.()

      assert blocked_since != nil
      assert chat(c) == %{}

      Repo.query!("DELETE FROM collector_nodes WHERE id = 'collector-b'")
      assert %{failed: 0, blocked: []} = pass(1500)

      assert %{
               "failed_passes" => 0,
               "failing_since" => nil,
               "blocked" => [],
               "blocked_since" => nil
             } = last.()

      assert chat(c) == %{120.0 => 3}
    end
  end

  describe "beside our own collection" do
    defp iso(t), do: t |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    # Our own collection: the channel's process, as it runs.
    defp channel_server!(c) do
      start_supervised!({Registry, keys: :unique, name: KickTracker.Tracking.registry()})
      pid = start_supervised!({ChannelServer, c})
      ChannelServer.info(pid)
      pid
    end

    defp livestream(c, started_at) do
      %{
        "broadcaster_user_id" => c.kick_user_id,
        "started_at" => iso(started_at),
        "viewer_count" => 100,
        "stream_title" => "first title",
        "category" => %{"id" => 15, "name" => "Just Chatting", "thumbnail" => ""},
        "language" => "en",
        "has_mature_content" => false
      }
    end

    defp metadata!(c, title, sent_at) do
      category = %{"id" => 15, "name" => "Just Chatting", "thumbnail" => ""}

      body = %{
        "broadcaster" => TestKick.user(c.kick_user_id, c.slug),
        "metadata" => %{
          "title" => title,
          "language" => "en",
          "has_mature_content" => false,
          "category" => category,
          "Category" => category
        }
      }

      {:ok, e} =
        TestKick.message("livestream.metadata.updated", body, sent_at: iso(sent_at))
        |> Envelope.decode()

      {:ok, [e]} = Events.ingest([e])
      e
    end

    defp ended!(ss, s),
      do:
        OtherSide.query!("UPDATE streams SET ended_at = $1, end_source = 'poll' WHERE id = $2", [
          at(s),
          ss
        ])

    test "an end our collection set, with a change after its last reading, stays", %{
      c: c,
      sc: sc,
      ss: ss
    } do
      pid = channel_server!(c)
      for s <- [-360, 0], do: send(pid, {:reading, livestream(c, at(-7200)), at(s)})
      send(pid, {:event, metadata!(c, "last title", at(45))})
      for s <- [60, 120, 180, 240, 300], do: send(pid, {:reading, :offline, at(s)})
      send(pid, {:reading, livestream(c, at(350)), at(360)})
      send(pid, {:reading, :offline, at(540)})
      ChannelServer.info(pid)
      ours = [[-7200.0, 0.0, "poll"], [350.0, 360.0, "poll"]]
      assert streams(c) == ours

      shadow_cover!(sc, "api", -360, 180)
      for s <- -360..0//60, do: shadow_sample!(sc, ss, s)
      ended!(ss, 0)
      pass(900)
      pass(1200)
      assert streams(c) == ours
      assert live(c) == []
    end

    test "a stream that began in our hole gets its readings once our collection has seen it",
         %{c: c, sc: sc, ss: ss} do
      pid = channel_server!(c)
      for s <- [-60, 0], do: send(pid, {:reading, livestream(c, at(-7200)), at(s)})
      ChannelServer.info(pid)

      # We poll nothing until 960. The shadow saw our stream end and another begin.
      shadow_cover!(sc, "api", -60, 1500)
      for s <- [60, 120], do: shadow_sample!(sc, ss, s)
      ended!(ss, 120)
      s2 = shadow_stream!(sc, 300, nil)
      for s <- 360..1200//60, do: shadow_sample!(sc, s2, s)

      # What is of a stream of ours is copied; the other stream's readings wait.
      assert %{filled: 2, skipped: 4} = pass(720)
      assert times("viewer_samples", c) == [-60.0, 0.0, 60.0, 120.0]
      assert streams(c) == [[-7200.0, nil, nil]]

      # We are back, and see the new stream live.
      for s <- 960..1200//60, do: send(pid, {:reading, livestream(c, at(300)), at(s)})
      ChannelServer.info(pid)
      assert streams(c) == [[-7200.0, 0.0, "poll"], [300.0, nil, nil]]
      id = our_stream(c, 300)

      assert %{filled: filled, skipped: 0} = pass(1260)
      assert filled >= 10

      assert Repo.query!(
               "SELECT extract(epoch from observed_at - $2::timestamptz)::float FROM viewer_samples WHERE stream_id = $1 ORDER BY 1",
               [id, at(0)]
             ).rows == for(s <- 360..1200//60, do: [s * 1.0])

      # The shadow's ten, each with its own claim; ours are ours.
      assert Enum.filter(imported(c, "api"), fn {a, b} -> a == b and a >= 360 end) ==
               for(s <- 360..900//60, do: {s * 1.0, s * 1.0})

      # The row is as our collection made it: open, and live.
      assert streams(c) == [[-7200.0, 0.0, "poll"], [300.0, nil, nil]]
      assert [%{stream_id: ^id}] = live(c)
      assert ChannelServer.info(pid).open_stream == at(300)

      # It ends by our own rules, at our last sight of it.
      for s <- [1260, 1320], do: send(pid, {:reading, :offline, at(s)})
      ChannelServer.info(pid)
      assert streams(c) == [[-7200.0, 0.0, "poll"], [300.0, 1200.0, "poll"]]
      assert live(c) == []

      before = everything()
      assert %{filled: 0, skipped: 0} = pass(1560)
      assert everything() == before
    end

    test "a stream open in our collection, which the shadow saw retitled and ended: ours to change and end",
         %{c: c, sc: sc, ss: ss} do
      pid = channel_server!(c)
      for s <- [-60, 0], do: send(pid, {:reading, livestream(c, at(-7200)), at(s)})
      ChannelServer.info(pid)

      changes = fn ->
        Repo.query!(
          "SELECT field, new_value, extract(epoch from occurred_at - $1::timestamptz)::float, source FROM stream_changes ORDER BY occurred_at, field",
          [at(0)]
        ).rows
      end

      ours = changes.()
      assert ["title", "first title", -60.0, "poll"] in ours

      # The shadow saw it twice more, under a new title, then ended its copy.
      shadow_cover!(sc, "api", -60, 420)
      for s <- [60, 120], do: shadow_sample!(sc, ss, s)

      OtherSide.query!(
        "INSERT INTO stream_changes (stream_id, occurred_at, field, old_value, new_value, source) VALUES ($1, $2, 'title', 'first title', 'second title', 'poll')",
        [ss, at(100)]
      )

      ended!(ss, 120)

      assert %{filled: 2, skipped: 0} = pass(480)
      assert times("viewer_samples", c) == [-60.0, 0.0, 60.0, 120.0]
      # Still open, in the table and in its process; no change of the shadow's.
      assert streams(c) == [[-7200.0, nil, nil]]
      assert [_] = live(c)
      assert ChannelServer.info(pid).open_stream == at(-7200)
      assert changes.() == ours

      # We see it again, retitled: a reading of an open stream, and the
      # change is ours, dated when we saw it.
      retitled = %{livestream(c, at(-7200)) | "stream_title" => "second title"}
      for s <- [540, 600], do: send(pid, {:reading, retitled, at(s)})
      ChannelServer.info(pid)
      assert streams(c) == [[-7200.0, nil, nil]]
      assert [_] = live(c)
      assert Enum.take(times("viewer_samples", c), -2) == [540.0, 600.0]
      assert changes.() == ours ++ [["title", "second title", 540.0, "poll"]]

      # It ends when our own polls stop seeing it, at our last sight of it.
      for s <- [660, 720], do: send(pid, {:reading, :offline, at(s)})
      ChannelServer.info(pid)
      assert streams(c) == [[-7200.0, 600.0, "poll"]]
      assert live(c) == []

      assert %{skipped: 0} = pass(1200)
      assert %{filled: 0} = pass(1500)
      assert streams(c) == [[-7200.0, 600.0, "poll"]]
      assert changes.() == ours ++ [["title", "second title", 540.0, "poll"]]
    end

    test "our collection restarted after a pass reads the copied readings as its own live evidence",
         %{c: c, sc: sc, ss: ss} do
      pid = channel_server!(c)
      for s <- [-60, 0], do: send(pid, {:reading, livestream(c, at(-7200)), at(s)})
      ChannelServer.info(pid)
      shadow_cover!(sc, "api", -60, 420)
      for s <- [60, 120], do: shadow_sample!(sc, ss, s)
      assert %{filled: 2} = pass(480)

      # A restart reads the stream from the database: last seen live at 120.
      stop_supervised!(ChannelServer)
      pid = start_supervised!({ChannelServer, c})
      assert ChannelServer.info(pid).open_stream == at(-7200)
      for s <- [540, 600], do: send(pid, {:reading, :offline, at(s)})
      ChannelServer.info(pid)
      assert streams(c) == [[-7200.0, 120.0, "poll"]]
      assert live(c) == []
    end

    test "readings of a month-long stream queue hours, not the month", %{c: c, sc: sc, ss: ss} do
      start = -30 * 86_400

      Repo.query!(
        "UPDATE streams SET started_at = $1, ended_at = $2, end_source = 'poll' WHERE channel_id = $3",
        [at(start), at(0), c.id]
      )

      OtherSide.query!("UPDATE streams SET started_at = $1 WHERE id = $2", [at(start), ss])
      mark!(c, "api", [0])
      shadow_cover!(sc, "api", 0, 300)

      for k <- 1..3 do
        shadow_extend!(sc, "api", k * 300)
        for s <- ((k - 1) * 300 + 60)..(k * 300)//60, do: shadow_sample!(sc, ss, s)
        assert %{filled: n} = pass(k * 300 + 180)
        assert n > 0
      end

      spans =
        for [%{"from" => a, "to" => b}] <- jobs() do
          {:ok, from, _} = DateTime.from_iso8601(a)
          {:ok, to, _} = DateTime.from_iso8601(b)
          DateTime.diff(to, from)
        end

      assert length(spans) == 3
      assert Enum.all?(spans, &(&1 <= 2 * 3600))
    end
  end

  describe "whatever the holes, the streams we have and the passes" do
    # Marks no further apart than the collectors' gap, as coverage periods.
    defp runs([]), do: []

    defp runs(times) do
      [first | rest] = Enum.sort(times)

      rest
      |> Enum.reduce([{first, first}], fn x, [{a, b} | acc] ->
        if x - b <= 150, do: [{a, x} | acc], else: [{x, x}, {a, b} | acc]
      end)
      |> Enum.reverse()
    end

    # An hour of both collectors, from 23:30 (so an hour's edge falls in
    # it): ours polls on the minute but for its outages; the shadow polls
    # at its own phase but for its own, and saw the channel live all along,
    # in one stream after another. We have the first, which our collection
    # may have ended early, and get the others at some pass, or never.
    # What is expected is worked out from those inputs alone.
    @tag timeout: 180_000
    property "what is of our streams is copied once, the rest waits, and the queued jobs rebuild all that changed",
             %{c: c} do
      a = our_stream(c, -7200)

      outages = fn longest ->
        list_of(tuple({integer(1800..5400), integer(60..longest)}), max_length: 3)
      end

      check all(
              # Half the time one outage alone, ending on the hour: what is
              # copied is all in one hour, and changes a figure of the next.
              down <-
                one_of([outages.(900), map(integer(120..900), &[{3600 - &1, &1}])]),
              shadow_down <- outages.(400),
              phase <- integer(0..59),
              starts <-
                frequency([
                  {1, constant([])},
                  {4, uniq_list_of(integer(2..57), min_length: 1, max_length: 2)}
                ]),
              ended <- one_of([constant(nil), integer(1800..5400)]),
              appears <- list_of(one_of([constant(nil), integer(0..4)]), length: 2),
              viewers <-
                list_of(frequency([{9, integer(50..150)}, {1, constant(5000)}]), length: 61),
              chat <- uniq_list_of(integer(0..59), min_length: 4, max_length: 12),
              counts <- list_of(integer(1..5), length: 12),
              streamless <- list_of(boolean(), length: 12),
              passes <- list_of(integer(2000..6000), min_length: 1, max_length: 4),
              # Half the time the passes before the last copy chat a few
              # chatters' rows at a time, leaving the rest for later ones.
              piece <- one_of([constant(200_000), integer(1..3)]),
              max_runs: 20,
              # A run takes over half a second: a failure is reported
              # before the smallest input is found.
              max_shrinking_steps: 30
            ) do
        up? = fn downs, x ->
          not Enum.any?(downs, fn {from, len} -> x >= from and x < from + len end)
        end

        starts = starts |> Enum.sort() |> Enum.map(&(&1 * 60 + 1830))
        stream_at = fn x -> Enum.max(Enum.filter([-7200 | starts], &(&1 <= x))) end

        {:error, :done} =
          Repo.transaction(
            fn ->
              # --- the shadow's side
              OtherSide.reset!()

              [[sc]] =
                OtherSide.query!(
                  "INSERT INTO channels (kick_user_id, slug, timezone, tracked_since, active, public, inserted_at, updated_at) VALUES (7100001, 'somestreamer', 'Etc/UTC', now(), true, true, now(), now()) RETURNING id"
                )

              OtherSide.query!(
                "INSERT INTO kick_users (id, username, seen_at) VALUES ($1, 'someone', now())",
                [@user]
              )

              theirs =
                for {start, finish} <- Enum.zip([-7200 | starts], starts ++ [nil]),
                    into: %{},
                    do: {start, shadow_stream!(sc, start, finish)}

              polls =
                for k <- 0..60,
                    x = 1800 + k * 60 + phase,
                    up?.(shadow_down, x),
                    do: {x, Enum.at(viewers, k)}

              for {x, v} <- polls, do: shadow_sample!(sc, theirs[stream_at.(x)], x, v)
              vouched = runs(Enum.map(polls, &elem(&1, 0)))

              for source <- ["api", "chat"],
                  {from, to} <- vouched,
                  do: shadow_cover!(sc, source, from, to)

              minutes =
                for {k, i} <- Enum.with_index(chat),
                    m = 1800 + k * 60,
                    up?.(shadow_down, m),
                    do:
                      {m, Enum.at(counts, i),
                       if(Enum.at(streamless, i), do: nil, else: stream_at.(m))}

              for {m, n, start} <- minutes do
                OtherSide.query!(
                  "INSERT INTO chat_minutes (channel_id, minute, stream_id, messages, chatters) VALUES ($1, $2, $3, $4, 1)",
                  [sc, at(m), start && theirs[start], n]
                )

                OtherSide.query!(
                  "INSERT INTO chat_minute_users (channel_id, minute, user_id, messages) VALUES ($1, $2, $3, $4)",
                  [sc, at(m), @user, n]
                )
              end

              # --- our side, with its rollups as they stood before any pass
              marks = for k <- 0..60, x = 1800 + k * 60, up?.(down, x), do: x
              native = runs(marks)

              for source <- ["api", "chat"],
                  {from, to} <- native,
                  do: covered!(c, source, at(from), at(to))

              own = for x <- marks, stream_at.(x) == -7200, ended == nil or x <= ended, do: x
              samples!(c, a, for(x <- own, do: {at(x), 100}))
              if ended, do: Stats.apply_stream(c.id, {:close, at(-7200), at(ended), :poll})

              rebuild = fn ->
                Rollups.hourly(at(-7200), at(10_800), c.id)

                for [id] <-
                      Repo.query!("SELECT id FROM streams WHERE channel_id = $1", [c.id]).rows,
                    do: Rollups.stream_stats(id)
              end

              rebuild.()

              # --- the passes, a stream of ours appearing before some of them
              times = Enum.sort(passes) ++ [9800]
              appearing = Enum.zip(starts, appears)

              summaries =
                for {p, i} <- Enum.with_index(times) do
                  for {start, j} <- appearing, j != nil, min(j, length(times) - 1) == i do
                    finish = Enum.find(starts, &(&1 > start))
                    Rollups.stream_stats(stream!(c, at(start), finish && at(finish)))
                  end

                  pass(p, chat_rows: if(p == 9800, do: 200_000, else: piece))
                end

              # --- what must be here, from the inputs alone
              have = for {start, j} <- appearing, j != nil, into: MapSet.new([-7200]), do: start

              ours? = fn x ->
                Enum.any?(native, fn {from, to} -> from <= x and x < to + 60 end)
              end

              cut? = fn m ->
                Enum.any?(native, fn {from, to} -> from < m + 60 and m < to + 60 end)
              end

              heard? = fn m -> Enum.any?(vouched, fn {from, to} -> from <= m and m <= to end) end

              {expected, waiting} =
                for({x, _} <- polls, not ours?.(x), do: {x * 1.0, stream_at.(x)})
                |> Enum.split_with(fn {_, start} -> start in have end)

              {copied, held} =
                minutes
                |> Enum.filter(fn {m, _, _} -> not cut?.(m) and heard?.(m) end)
                |> Enum.split_with(fn {_, _, start} -> start == nil or start in have end)

              # Every reading of a stream of ours outside our periods, in
              # its stream, once; none of a stream we lack.
              assert Enum.sort(
                       for [t, start] <-
                             Repo.query!(
                               "SELECT v.observed_at, s.started_at FROM viewer_samples v JOIN streams s ON s.id = v.stream_id WHERE v.channel_id = $1",
                               [c.id]
                             ).rows,
                           do: {secs(t), round(secs(start))}
                     ) == Enum.sort(expected ++ for(x <- own, do: {x * 1.0, -7200}))

              # Each with a claim of its own, and no claim for one that waits.
              assert imported(c, "api") == Enum.sort(for {x, _} <- expected, do: {x, x})

              # Every whole minute heard by the shadow and not by us, with
              # its count, in its stream; none of a stream we lack, nor a
              # claim over it.
              assert chat(c) == Map.new(copied, fn {m, n, _} -> {m * 1.0, n} end)

              assert Map.new(
                       Repo.query!(
                         "SELECT m.minute, s.started_at FROM chat_minutes m LEFT JOIN streams s ON s.id = m.stream_id WHERE m.channel_id = $1",
                         [c.id]
                       ).rows,
                       fn [m, start] -> {round(secs(m)), start && round(secs(start))} end
                     ) == Map.new(copied, fn {m, _, start} -> {m, start} end)

              periods = imported(c, "chat")

              claimed? = fn m ->
                Enum.any?(periods, fn {from, to} -> from <= m and m <= to end)
              end

              for {m, _, _} <- copied, do: assert(claimed?.(m))
              for {m, _, _} <- held, do: refute(claimed?.(m))

              # No message counted twice, however many passes.
              assert Map.new(
                       Repo.query!(
                         "SELECT s.started_at, u.messages FROM chat_stream_users u JOIN streams s ON s.id = u.stream_id WHERE s.channel_id = $1",
                         [c.id]
                       ).rows,
                       fn [start, n] -> {round(secs(start)), n} end
                     ) ==
                       Enum.reduce(copied, %{}, fn
                         {_, _, nil}, acc -> acc
                         {_, n, start}, acc -> Map.update(acc, start, n, &(&1 + n))
                       end)

              # What waits is said.
              assert List.last(summaries).skipped == length(waiting) + length(held)

              # Every copied row is in a job of its channel, with its
              # stream, whose span is bounded by what was copied.
              ids =
                Map.new(
                  Repo.query!("SELECT started_at, id FROM streams WHERE channel_id = $1", [c.id]).rows,
                  fn [start, id] -> {round(secs(start)), id} end
                )

              spans =
                for [%{"channel_id" => channel, "from" => from, "to" => to, "stream_ids" => of}] <-
                      jobs() do
                  {:ok, from, _} = DateTime.from_iso8601(from)
                  {:ok, to, _} = DateTime.from_iso8601(to)
                  assert channel == c.id
                  assert secs(from) >= 1800 - 151 and secs(to) <= 5460 + 151
                  {secs(from), secs(to), of}
                end

              for {x, start} <- expected,
                  do:
                    assert(
                      Enum.any?(spans, fn {from, to, of} ->
                        from <= x and x <= to and ids[start] in of
                      end)
                    )

              for {m, _, start} <- copied,
                  do:
                    assert(
                      Enum.any?(spans, fn {from, to, of} ->
                        from <= m and m < to and (start == nil or ids[start] in of)
                      end)
                    )

              # A pass over the same input changes nothing.
              before = everything()
              assert %{filled: 0} = pass(10_100)
              assert everything() == before

              # The queued jobs leave the derived tables as a rebuild of
              # everything would (`new_chatters` aside: a chatter copied
              # into an earlier stream is not recounted in later ones,
              # project.md §10.5).
              run_jobs!()

              derived = fn ->
                for sql <- [
                      "SELECT hour, samples, avg_viewers, peak_viewers, hours_watched, chat_minutes, messages FROM hourly_stats WHERE channel_id = $1 ORDER BY hour",
                      "SELECT stream_id, samples, avg_viewers, peak_viewers, hours_watched, unique_chatters, messages FROM stream_stats WHERE channel_id = $1 ORDER BY stream_id",
                      "SELECT observed_at, reason FROM viewer_flags WHERE channel_id = $1 ORDER BY observed_at"
                    ],
                    do: Repo.query!(sql, [c.id]).rows
              end

              by_jobs = derived.()
              rebuild.()
              assert derived.() == by_jobs

              # And a stream's figures add up to its hours'.
              [hourly, streams] =
                for table <- ~w(hourly_stats stream_stats) do
                  hd(
                    Repo.query!(
                      "SELECT coalesce(sum(samples), 0)::int, max(peak_viewers), coalesce(sum(hours_watched), 0) FROM #{table} WHERE channel_id = $1",
                      [c.id]
                    ).rows
                  )
                end

              assert Enum.take(hourly, 2) == Enum.take(streams, 2)
              assert hd(hourly) == length(expected) + length(own)
              assert_in_delta List.last(hourly), List.last(streams), 1.0e-9

              Repo.rollback(:done)
            end,
            timeout: :infinity
          )
      end
    end
  end
end
