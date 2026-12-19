defmodule KickTracker.Collector.BackfillPlanTest do
  @moduledoc """
  What the shadow may fill, pure: our holes from our own periods only,
  inside what the shadow vouches for and settled, with claims no larger
  than the readings and whole minutes copied with them.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias KickTracker.Collector.BackfillPlan

  @t0 ~U[2026-09-01 23:00:00.000000Z]
  @ms 1_000
  # Seconds (float allowed) from @t0, to the microsecond.
  defp t(s), do: DateTime.add(@t0, round(s * 1_000_000), :microsecond)
  defp r(a, b), do: {t(a), t(b)}
  defp us(%DateTime{} = d), do: DateTime.to_unix(d, :microsecond)
  # The readings to copy, nothing imported yet.
  defp copied(p, times, have \\ []), do: elem(BackfillPlan.readings(p, times, have, []), 0)

  defp plan(native, shadow, pad, now, opts \\ []) do
    BackfillPlan.plan(native, shadow, pad,
      from: Keyword.get(opts, :from, t(-86_400)),
      now: now,
      settle_s: Keyword.get(opts, :settle_s, 120),
      horizon: Keyword.get(opts, :horizon),
      bound: Keyword.get(opts, :bound)
    )
  end

  describe "the incident: our hole [23:06:00.00, 23:09:00.46)" do
    # We polled until 23:05:00 (vouching to 23:06:00) and again from
    # 23:09:00.46; the shadow polled all along, at :32 of each minute.
    setup do
      %{native: [r(-3600, 300), r(540.46, 1200)], shadow: [r(-3600, 1200)]}
    end

    test "a pass at 23:10:00.75 copies only what is settled, and the next one the rest", ctx do
      samples = [t(392), t(452), t(512)]
      first = plan(ctx.native, ctx.shadow, 60, t(600.75))
      # Settled up to 23:08:00.75: one reading's claim fits, the next one's doesn't yet.
      assert BackfillPlan.ranges(first) == [r(360, 480.75)]
      assert BackfillPlan.readings(first, samples, [], []) == {[t(392)], [t(392)]}
      assert BackfillPlan.offline(first, [], [], []) == []

      # The next pass looks at the original hole again, not at what is left of it.
      second = plan(ctx.native, ctx.shadow, 60, t(900.75))
      assert BackfillPlan.ranges(second) == [r(360, 540.46)]

      assert BackfillPlan.readings(second, samples, [t(392)], [r(392, 392)]) ==
               {[t(452), t(512)], [t(452), t(512)]}

      # Offline, the hole is recorded as one period vouching for it.
      assert BackfillPlan.offline(second, [], [], []) == [r(360, 480.46)]
      # Live, what is left between the readings is shorter than a cadence.
      assert BackfillPlan.offline(second, [r(392, 392), r(452, 452), r(512, 512)], [], []) == []
    end

    test "the chat minute 23:08 is copied once settled (four minutes)", ctx do
      assert BackfillPlan.minutes(plan(ctx.native, ctx.shadow, 60, t(600.75), settle_s: 240)) ==
               []

      assert BackfillPlan.minutes(plan(ctx.native, ctx.shadow, 60, t(900.75), settle_s: 240)) ==
               [t(360), t(420), t(480)]
    end
  end

  test "a prefix filled earlier leaves the rest of the hole to the next pass, whatever its length" do
    # Imported rows take no part: the hole is the one our own periods leave.
    for pad <- [60, 300, 900], left <- [pad - 0.3, 1, 0.000001] do
      native = [r(-3600, 0), r(2 * pad + 1000, 5000)]
      hole_end = 2 * pad + 1000
      late = hole_end - left
      p = plan(native, [r(-3600, 5000)], pad, t(hole_end + 200))
      assert [%{from: from, to: to}] = p.holes
      assert {from, to} == {us(t(pad)), us(t(hole_end))}

      assert BackfillPlan.readings(p, [t(pad), t(late)], [t(pad)], [r(pad, pad)]) ==
               {[t(late)], [t(late)]}
    end
  end

  test "an open hole is a candidate only once our last mark plus one cadence is settled" do
    for pad <- [60, 300, 900], {offset_ms, ranges?} <- [{-1, true}, {0, false}, {1, false}] do
      now = t(10_000)
      # Our last mark L, with L + pad = now - settle + offset.
      last = DateTime.add(t(10_000 - 120 - pad), offset_ms, :millisecond)
      p = plan([{t(0), last}], [r(0, 10_000)], pad, now)
      assert BackfillPlan.ranges(p) != [] == ranges?

      if ranges?, do: assert(BackfillPlan.ranges(p) == [{DateTime.add(last, pad), t(9880)}])
    end
  end

  test "the journal's oldest pending write moves the cutoff; unavailable, open holes wait" do
    native = [r(0, 100), r(400, 500)]
    shadow = [r(0, 3000)]
    # Pending since 1000: settled up to 880.
    p = plan(native, shadow, 60, t(3000), horizon: t(1000))
    assert BackfillPlan.ranges(p) == [r(160, 400), r(560, 880)]

    # Unavailable: the closed hole is ours to judge (the period closing it
    # was written), the open one isn't.
    p = plan(native, shadow, 60, t(3000), horizon: :unavailable)
    assert BackfillPlan.ranges(p) == [r(160, 280)]
  end

  test "the other collectors' journals cap every cutoff, closed holes too" do
    native = [r(0, 100), r(400, 500)]
    shadow = [r(0, 3000)]
    p = plan(native, shadow, 60, t(3000), bound: t(300))
    assert BackfillPlan.ranges(p) == [r(160, 180)]
    p = plan(native, shadow, 60, t(3000), horizon: :unavailable, bound: t(300))
    assert BackfillPlan.ranges(p) == [r(160, 180)]
    assert BackfillPlan.ranges(plan(native, shadow, 60, t(3000), bound: t(0))) == []
  end

  test "nothing is a candidate where the shadow wasn't collecting either" do
    p = plan([r(0, 600)], [r(0, 300), r(2000, 2400)], 60, t(5000))
    assert BackfillPlan.ranges(p) == [r(2000, 2460)]
  end

  test "lookback clipping inside an older hole keeps the hole's real start" do
    native = [r(-7200, -3600), r(600, 900)]
    p = plan(native, [r(-7200, 900)], 60, t(2000), from: t(0))
    assert [%{from: from, to: to, ranges: [{a, b}]}] = p.holes
    assert {from, to, a, b} == {us(t(-3540)), us(t(600)), us(t(0)), us(t(600))}
    # Offline: recorded from the lookback start, as far as we can see.
    assert BackfillPlan.offline(p, [], [], []) == [r(0, 540)]
  end

  describe "a claim is no larger than its reading" do
    test "a short jitter hole with no shadow reading in it copies nothing" do
      # A poll 3 s late: a 3 s hole; the shadow's reading is before it.
      p = plan([r(0, 60), r(123, 600)], [r(0, 600)], 60, t(1000))
      assert BackfillPlan.ranges(p) == [r(120, 123)]
      assert copied(p, [t(90), t(150)]) == []
      assert BackfillPlan.minutes(p) == []
    end

    test "a reading inside the hole is copied, its claim from its own time" do
      p = plan([r(0, 60), r(123, 600)], [r(0, 600)], 60, t(1000))
      assert copied(p, [t(121.5)]) == [t(121.5)]
    end

    test "a reading whose claim runs past what the shadow vouches for waits" do
      # The shadow's coverage stops at 200 (vouching to 260): a reading at
      # 230 claims [230, 290), 30 s of it unvouched.
      p = plan([r(0, 60)], [r(0, 200)], 60, t(2000))
      assert copied(p, [t(150), t(230)]) == [t(150)]
    end

    for {pad, settle} <- [{60, 120}, {300, 120}, {900, 120}] do
      test "a reading just before we resumed (cadence #{pad}s) waits for its own settling" do
        pad = unquote(pad)
        settle = unquote(settle)
        # We resumed at 1000; the shadow's reading at 998.8 claims [998.8, 1000).
        native = [r(0, 10), r(1000, 5000)]
        reading = t(998.8)
        early = plan(native, [r(0, 5000)], pad, t(1000 + settle - 1), settle_s: settle)
        assert copied(early, [reading]) == []
        late = plan(native, [r(0, 5000)], pad, t(1000 + settle), settle_s: settle)
        assert copied(late, [reading]) == [reading]
      end
    end
  end

  describe "chat minutes" do
    test "aligned inward: a candidate starting at :00, :00.000001, :30 or :59.999999" do
      for {start, first} <- [{0, 0}, {0.000001, 60}, {30, 60}, {59.999999, 60}] do
        # Our period vouching up to `start`, and from 600 on.
        p = plan([{t(-600), t(start - 60)}, r(600, 900)], [r(-600, 900)], 60, t(2000))
        assert hd(BackfillPlan.minutes(p)) == t(first)
        assert List.last(BackfillPlan.minutes(p)) == t(540)
      end

      p = plan([r(-600, 0), r(599.999999, 900)], [r(-600, 900)], 60, t(2000))
      assert List.last(BackfillPlan.minutes(p)) == t(480)
    end

    test "adjacent shadow periods make a whole minute; a 1 µs gap doesn't" do
      native = [r(-600, 0), r(600, 900)]
      # The first vouches to 150 (90 + 60); the second starts there.
      touching = [r(-600, 90), r(150, 900)]
      gap = [r(-600, 90), r(150.000001, 900)]
      assert t(120) in BackfillPlan.minutes(plan(native, touching, 60, t(2000)))
      refute t(120) in BackfillPlan.minutes(plan(native, gap, 60, t(2000)))
      assert t(180) in BackfillPlan.minutes(plan(native, gap, 60, t(2000)))
    end

    test "a cutoff in the middle of a minute leaves that minute for later" do
      p = plan([r(-600, 0)], [r(-600, 1000)], 60, t(270 + 240), settle_s: 240)
      assert BackfillPlan.minutes(p) == [t(60), t(120), t(180)]
    end

    test "the shadow's row where we have none; ours only when it counts the same" do
      minutes = for m <- 0..6, do: t(m * 60)
      # 60: a minute we heard part of; 120: one a pass copied and died before
      # recording; 300: every chatter in it removed here, still counted.
      shadow = %{t(0) => 2, t(120) => 3, t(240) => 1, t(300) => 5}
      local = %{t(60) => 4, t(120) => 3}
      # 240 and 360 were recorded earlier as quiet.
      imported = [r(240, 240), r(360, 360)]

      {copy, runs} = BackfillPlan.chat(minutes, shadow, local, imported)
      assert copy == [t(0), t(240), t(300)]
      assert runs == [r(0, 0), r(120, 180), r(300, 300)]
    end
  end

  describe "readings" do
    test "one copied by a pass that died before recording it is recorded, not copied" do
      p = plan([r(-600, 0), r(360, 1000)], [r(-600, 1000)], 60, t(2000))
      assert BackfillPlan.readings(p, [t(120)], [t(120)], []) == {[], [t(120)]}
      assert BackfillPlan.readings(p, [t(120)], [t(120)], [r(120, 120)]) == {[], []}
    end

    test "inside a range the first backfill imported, our own poll wins over the shadow's" do
      # [60, 360) imported, then extended over our polls at 240, 300, 360.
      p = plan([r(-600, 0), r(420, 1000)], [r(-600, 1000)], 60, t(2000))
      shadow = for x <- 5..485//60, do: t(x)
      have = for x <- [65, 125, 240, 300, 360], do: t(x)
      assert BackfillPlan.readings(p, shadow, have, [r(60, 360)]) == {[t(185)], []}
      # Outside such a range, nearness means nothing.
      assert BackfillPlan.readings(p, [t(245)], [t(240)], []) == {[t(245)], [t(245)]}
    end

    test "a reading whose claim runs past imported periods is recorded, though its time is covered" do
      p = plan([r(-600, 0), r(400, 1000)], [r(-600, 1000)], 60, t(2000))
      # 60 is imported (vouching to 120); 119's claim runs to 179.
      assert BackfillPlan.readings(p, [t(60), t(119)], [t(60)], [r(60, 60)]) ==
               {[t(119)], [t(119)]}

      # Wholly vouched for: nothing to record.
      assert BackfillPlan.readings(p, [t(119)], [t(119)], [r(60, 119)]) == {[], []}
    end

    test "nearness is the same poll only for the same stream" do
      p = plan([r(-600, 0), r(420, 1000)], [r(-600, 1000)], 60, t(2000))
      # Ours at 240 of stream 1; the shadow's at 260 of stream 2.
      # Copied; the imported period already vouches for its claim.
      assert BackfillPlan.readings(p, [{t(260), 2}], [{t(240), 1}], [r(60, 360)]) ==
               {[t(260)], []}

      assert BackfillPlan.readings(p, [{t(260), 1}], [{t(240), 1}], [r(60, 360)]) == {[], []}
    end
  end

  describe "offline" do
    test "less the shadow's streams; a piece shorter than a cadence only at the hole's end" do
      p = plan([r(-600, 0), r(600, 1000)], [r(-600, 1000)], 60, t(2000))
      assert BackfillPlan.offline(p, [], [r(100, 200)], []) == [r(200, 540)]
      assert BackfillPlan.offline(p, [], [{t(300), nil}], []) == [r(60, 240)]
      assert BackfillPlan.offline(p, [], [r(100, 570)], []) == [r(570, 570)]
      assert BackfillPlan.offline(p, [r(60, 480)], [], []) == [r(540, 540)]
      assert BackfillPlan.offline(p, [r(60, 540)], [], []) == []
    end

    test "less the cadence after each of the shadow's readings, copied or not" do
      p = plan([r(-600, 0), r(600, 1000)], [r(-600, 1000)], 60, t(2000))
      # A stream the shadow ended on a poll ends at its last reading: the
      # cadence that reading speaks for is not offline.
      assert BackfillPlan.offline(p, [], [r(90, 120)], [t(120)]) == [r(180, 540)]
      # A reading in the cadence before the hole speaks for its first seconds.
      assert BackfillPlan.offline(p, [], [], [t(30)]) == [r(90, 540)]
      # One past its stream's end (the API lists a stream a few seconds longer).
      assert BackfillPlan.offline(p, [], [r(100, 200)], [t(205)]) == [r(265, 540)]
    end

    test "only closed, settled holes" do
      open = plan([r(-600, 0)], [r(-600, 1000)], 60, t(2000))
      assert BackfillPlan.offline(open, [], [], []) == []
      unsettled = plan([r(-600, 0), r(600, 1000)], [r(-600, 1000)], 60, t(700))
      assert BackfillPlan.offline(unsettled, [], [], []) == []
    end
  end

  test "reordered, duplicated or overlapping periods plan the same" do
    native = [r(0, 100), r(400, 500), r(450, 460)]
    shadow = [r(0, 300), r(200, 3000), r(0, 300)]
    a = plan(native, shadow, 60, t(5000))
    b = plan(Enum.shuffle(native ++ native), Enum.reverse(shadow), 60, t(5000))
    assert a == b
  end

  test "touching and equal bounds leave no zero-length range" do
    # Our period vouches exactly up to where the next starts, and the shadow
    # vouches exactly the hole.
    p = plan([r(0, 100), r(160, 300), r(420, 500)], [r(300, 360)], 60, t(5000))
    assert BackfillPlan.ranges(p) == [r(360, 420)]
    assert BackfillPlan.minutes(p) == [t(360)]
  end

  property "ranges are positive, inside our holes and the shadow's coverage; minutes whole" do
    periods =
      list_of(
        bind(integer(0..30_000_000), fn a ->
          map(integer(0..600_000), fn len -> {a, a + len} end)
        end),
        max_length: 6
      )

    check all(
            native <- periods,
            shadow <- periods,
            pad <- member_of([60, 300, 900]),
            now <- integer(0..40_000_000),
            horizon <- one_of([constant(nil), constant(:unavailable), integer(0..40_000_000)])
          ) do
      at = fn ms -> DateTime.add(@t0, ms, :millisecond) end
      to_dt = fn ps -> for {a, b} <- ps, do: {at.(a), at.(b)} end
      horizon = if is_integer(horizon), do: at.(horizon), else: horizon

      p =
        BackfillPlan.plan(to_dt.(native), to_dt.(shadow), pad,
          from: at.(1_000_000),
          now: at.(now),
          settle_s: 120,
          horizon: horizon
        )

      covered? = fn ps, x ->
        Enum.any?(ps, fn {a, b} -> a <= x and x < b + pad * @ms end)
      end

      for {a, b} <- BackfillPlan.ranges(p) do
        assert DateTime.before?(a, b)
        assert not DateTime.before?(a, at.(1_000_000))
        assert DateTime.compare(b, at.(now - 120_000)) != :gt

        for x <- [a, DateTime.add(b, -1, :microsecond)] do
          ms = DateTime.diff(x, @t0, :microsecond) / 1000
          refute covered?.(native, ms)
          assert covered?.(shadow, ms)
        end
      end

      for m <- BackfillPlan.minutes(p) do
        assert m.second == 0 and elem(m.microsecond, 0) == 0

        assert Enum.any?(BackfillPlan.ranges(p), fn {a, b} ->
                 not DateTime.before?(m, a) and
                   DateTime.compare(DateTime.add(m, 60), b) != :gt
               end)
      end
    end
  end
end
