defmodule KickTracker.Collector.BackfillModelTest do
  @moduledoc """
  `BackfillPlan` run pass after pass over a model of both collectors:
  outages, failed polls, late polls (the shadow's at a phase that may move
  from one poll to the next), journals that commit late (in order),
  chat messages heard by either side, a channel the shadow saw live or
  offline, passes at random times and repeated. Once everything is
  committed, what the passes imported is what one pass over the final
  state imports (offline periods recorded in pieces may miss a sliver
  shorter than a cadence where the shadow's coverage stopped), a repeated
  pass changes nothing, every claim is backed by evidence and no chat
  minute is counted twice; every copied reading's claim is covered by what
  was recorded for it.

  `Coverage.mark/5` is modelled here as it works (extends the latest row
  if it is ours, has the same result and is recent enough; an imported
  row is the latest like any other); `Stats.CoverageTest` checks the real one.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias KickTracker.Collector.BackfillPlan

  @t0 ~U[2026-09-01 00:00:00.000000Z]
  @span 3600
  # Everything is committed by then.
  @settled 8000
  # {source, pad, max_gap (as the collectors mark), settle}
  @configs [
    {"api", 60, 150, 120},
    {"subscribers", 300, 660, 120},
    {"followers", 900, 1000, 120},
    {"chat", 60, 150, 240}
  ]

  defp t(s), do: DateTime.add(@t0, s)
  defp s(%DateTime{} = d), do: DateTime.diff(d, @t0)

  property "incremental passes import what one final pass would, once, with evidence" do
    outages = list_of(tuple({integer(0..@span), integer(1..1500)}), max_length: 3)
    cycle = fn range -> list_of(integer(range), length: 40) end

    check all(
            {source, pad, gap, settle} <- member_of(@configs),
            native_down <- outages,
            shadow_down <- outages,
            failures <- list_of(integer(0..60), max_length: 3),
            jitter <- cycle.(0..9),
            native_delay <- cycle.(0..400),
            shadow_delay <- cycle.(0..300),
            phase <- integer(0..(pad - 1)),
            shadow_jitter <- list_of(one_of([constant(0), integer(0..(pad - 1))]), length: 40),
            messages <- list_of(integer(0..(@span - 1)), max_length: 30),
            passes <- list_of(integer(60..(@span + 900)), max_length: 15),
            repeat <- list_of(integer(0..14), max_length: 3),
            offline <- boolean(),
            max_runs: 300
          ) do
      cfg = %{source: source, pad: pad, gap: gap, settle: settle, offline: offline}
      up? = fn downs, x -> not Enum.any?(downs, fn {a, len} -> x >= a and x < a + len end) end
      at = fn list, i -> Enum.at(list, rem(i, length(list))) end

      native_marks =
        for k <- 0..div(@span, pad),
            x = k * pad + at.(jitter, k) * div(pad, 60),
            up?.(native_down, x),
            do: {x, {:mark, x, k not in failures}}

      shadow_marks =
        for k <- 0..div(@span, pad),
            x = k * pad + rem(phase + at.(shadow_jitter, k), pad),
            up?.(shadow_down, x),
            do: {x, {:mark, x, true}}

      rows_of = fn downs ->
        if source == "chat",
          do:
            for(
              {m, n} <-
                messages
                |> Enum.filter(&up?.(downs, &1))
                |> Enum.frequencies_by(&(div(&1, 60) * 60)),
              do: {m + 61, {:row, m, n}}
            ),
          else: []
      end

      world = %{
        native: commit(native_marks ++ rows_of.(native_down), native_delay),
        shadow: commit(shadow_marks ++ rows_of.(shadow_down), shadow_delay)
      }

      times = Enum.sort(passes ++ Enum.map(repeat, &at.(passes ++ [0], &1)))
      incremental = Enum.reduce(times ++ [@settled], new_state(), &pass(&2, world, cfg, &1))
      again = pass(incremental, world, cfg, @settled)
      reference = pass(new_state(), world, cfg, @settled)

      # A repeated pass changes nothing.
      assert again == incremental
      # Passes over time import what one pass over the final state does.
      assert incremental.readings == reference.readings
      assert incremental.copies == reference.copies

      cond do
        source == "chat" -> assert minutes(incremental) == minutes(reference)
        source == "api" and offline -> offline_close!(incremental, reference, pad)
        true -> assert incremental.pieces == MapSet.new()
      end

      evidence!(incremental, world, cfg)
    end
  end

  # Ops in the order they were made, each with when it was committed: in
  # order, never before an earlier one.
  defp commit(ops, delays) do
    ops
    |> Enum.sort()
    |> Enum.with_index()
    |> Enum.map_reduce(0, fn {{made, op}, i}, prev ->
      c = max(prev, made + Enum.at(delays, rem(i, length(delays))))
      {%{made: made, committed: c, op: op}, c}
    end)
    |> elem(0)
  end

  defp new_state,
    do: %{
      table: %{},
      applied: 0,
      native_rows: %{},
      readings: MapSet.new(),
      copies: MapSet.new(),
      pieces: MapSet.new()
    }

  defp pass(state, world, cfg, p) do
    state = apply_native(state, world.native, p, cfg.gap)
    pending = Enum.at(world.native, state.applied)
    shadow = Enum.filter(world.shadow, &(&1.committed <= p))
    shadow_table = Enum.reduce(shadow, %{}, &mark_op(&2, &1.op, cfg.gap))

    plan =
      BackfillPlan.plan(periods(state.table, nil), periods(shadow_table, nil), cfg.pad,
        from: t(-100_000),
        now: t(p),
        settle_s: cfg.settle,
        horizon: pending && t(pending.made)
      )

    imported = periods(state.table, :shadow)

    cond do
      cfg.source == "chat" ->
        shadow_rows = for %{op: {:row, m, n}} <- shadow, into: %{}, do: {m, n}

        local =
          Map.merge(Map.new(state.copies, &{&1, shadow_rows[&1]}), state.native_rows)
          |> Map.new(fn {m, n} -> {t(m), n} end)

        shadow_rows = Map.new(shadow_rows, fn {m, n} -> {t(m), n} end)
        {copy, runs} = BackfillPlan.chat(BackfillPlan.minutes(plan), shadow_rows, local, imported)
        %{insert(state, runs) | copies: Enum.into(Enum.map(copy, &s/1), state.copies)}

      cfg.source == "api" and cfg.offline ->
        # Polls with no reading, and no stream.
        pieces = BackfillPlan.offline(plan, imported, [], [])
        state = insert(state, pieces)
        %{state | pieces: Enum.into(pieces, state.pieces, fn {a, b} -> {s(a), s(b)} end)}

      true ->
        readings = for %{op: {:mark, x, true}} <- shadow, do: t(x)

        ours =
          for %{op: {:mark, x, true}} <- Enum.take(world.native, state.applied), do: t(x)

        have = Enum.map(state.readings, &t/1) ++ ours
        {copy, cover} = BackfillPlan.readings(plan, readings, have, imported)
        state = insert(state, Enum.map(cover, &{&1, &1}))
        %{state | readings: Enum.into(Enum.map(copy, &s/1), state.readings)}
    end
  end

  defp apply_native(state, ops, p, gap) do
    {now, _} = ops |> Enum.drop(state.applied) |> Enum.split_while(&(&1.committed <= p))

    Enum.reduce(now, state, fn
      %{op: {:row, m, n}}, st ->
        %{st | native_rows: Map.put(st.native_rows, m, n), applied: st.applied + 1}

      %{op: op}, st ->
        %{st | table: mark_op(st.table, op, gap), applied: st.applied + 1}
    end)
  end

  # Coverage.mark/5.
  defp mark_op(table, {:row, _, _}, _gap), do: table

  defp mark_op(table, {:mark, x, ok}, gap) do
    latest = table |> Map.values() |> Enum.max_by(&{&1.from, &1.id}, fn -> nil end)

    case latest do
      %{collector: nil, ok: ^ok, to: to, id: id} when to >= x - gap and to <= x ->
        Map.put(table, id, %{latest | to: x})

      _ ->
        id = map_size(table)
        Map.put(table, id, %{id: id, from: x, to: x, ok: ok, collector: nil})
    end
  end

  defp insert(state, periods) do
    table =
      Enum.reduce(periods, state.table, fn {a, b}, table ->
        id = map_size(table)
        Map.put(table, id, %{id: id, from: s(a), to: s(b), ok: true, collector: :shadow})
      end)

    %{state | table: table}
  end

  defp periods(table, collector),
    do: for({_, %{ok: true, collector: ^collector} = r} <- table, do: {t(r.from), t(r.to)})

  defp minutes(state),
    do:
      for({a, b} <- periods(state.table, :shadow), m <- s(a)..s(b)//60, into: MapSet.new(), do: m)

  # What the offline pieces claim outside our own periods: the passes'
  # never more than one final pass's, and short of it only by slivers.
  defp offline_close!(incremental, reference, pad) do
    native = merge(for {a, b} <- periods(incremental.table, nil), do: {s(a), s(b) + pad})
    claimed = fn st -> merge(for {a, b} <- st.pieces, do: {a, b + pad}) |> minus(native) end
    {inc, ref} = {claimed.(incremental), claimed.(reference)}
    assert minus(inc, ref) == []
    for {a, b} <- minus(ref, inc), do: assert(b - a < pad)
  end

  defp minus(ranges, taken) do
    Enum.flat_map(ranges, fn {a, b} ->
      {pieces, rest} =
        Enum.reduce(taken, {[], a}, fn {x, y}, {acc, at} ->
          cond do
            y <= at or x >= b -> {acc, at}
            x > at -> {[{at, x} | acc], max(at, y)}
            true -> {acc, max(at, y)}
          end
        end)

      Enum.reverse(if rest < b, do: [{rest, b} | pieces], else: pieces)
    end)
  end

  # Every claim checked against the final state of both sides.
  defp evidence!(state, world, cfg) do
    pad = cfg.pad
    native = merge(for {a, b} <- periods(state.table, nil), do: {s(a), s(b) + pad})
    shadow_table = Enum.reduce(world.shadow, %{}, &mark_op(&2, &1.op, cfg.gap))
    vouched = merge(for {a, b} <- periods(shadow_table, nil), do: {s(a), s(b) + pad})

    resumes = fn x ->
      native |> Enum.map(&elem(&1, 0)) |> Enum.filter(&(&1 > x)) |> Enum.min(fn -> nil end)
    end

    ours? = fn a, b -> Enum.any?(native, fn {x, y} -> x < b and a < y end) end
    vouched? = fn a, b -> Enum.any?(vouched, fn {x, y} -> x <= a and b <= y end) end

    # What we recorded: our periods and those imported, each with its pad.
    recorded =
      merge(native ++ for({a, b} <- periods(state.table, :shadow), do: {s(a), s(b) + pad}))

    for x <- state.readings do
      claim_end = min(x + pad, resumes.(x) || x + pad)
      refute ours?.(x, x + 1)
      assert vouched?.(x, claim_end)
      assert Enum.any?(recorded, fn {a, b} -> a <= x and claim_end <= b end)
    end

    # Complete, from the inputs alone (not the planner's): every reading
    # the shadow made outside our periods is here once all has settled.
    if cfg.source != "chat" and not (cfg.source == "api" and cfg.offline) do
      for %{op: {:mark, x, true}} <- world.shadow,
          not ours?.(x, x + 1),
          do: assert(x in state.readings)
    end

    for {a, b} <- state.pieces do
      claim_end = min(b + pad, resumes.(a))
      refute ours?.(a, claim_end)
      assert vouched?.(a, claim_end)
    end

    if cfg.source == "chat", do: chat_evidence!(state, world, ours?, vouched?)
  end

  defp chat_evidence!(state, world, ours?, vouched?) do
    shadow_rows = for %{op: {:row, m, n}} <- world.shadow, into: %{}, do: {m, n}

    for m <- MapSet.union(minutes(state), state.copies) do
      refute ours?.(m, m + 60)
      assert vouched?.(m, m + 60)
    end

    # Silence recorded, then the shadow's row: copied by a later pass.
    for m <- minutes(state), Map.has_key?(shadow_rows, m) do
      # Ours recorded only when it is the shadow's own count.
      if n = state.native_rows[m],
        do: assert(n == shadow_rows[m]),
        else: assert(m in state.copies)
    end

    # Complete, from the inputs alone: every minute of the shadow's wholly
    # outside our periods and vouched for is here.
    for {m, _} <- shadow_rows,
        not ours?.(m, m + 60),
        vouched?.(m, m + 60),
        do: assert(m in state.copies or Map.has_key?(state.native_rows, m))

    # Never a minute counted by both sides.
    assert MapSet.disjoint?(state.copies, MapSet.new(Map.keys(state.native_rows)))
  end

  defp merge(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {a, b}, [{pa, pb} | rest] when a <= pb -> [{pa, max(pb, b)} | rest]
      r, acc -> [r | acc]
    end)
    |> Enum.reverse()
  end
end
