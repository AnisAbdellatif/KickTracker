defmodule KickTracker.Collector.BackfillPlan do
  @moduledoc """
  What the shadow collector may fill (project.md §10.5), pure: for one
  channel and one source, which of the shadow's readings and chat minutes
  to copy, and which `coverage` to record for them.

  Coverage is evidence, not data: a period of working outcomes `{from, to}`
  vouches for `[from, to + pad)` (one cadence past its last outcome, as
  the health page counts it). Intervals are half-open, in microseconds.

    * **Our holes** are the time our own periods (`collector IS NULL`)
      don't vouch for. Rows imported from the shadow take no part, so a
      fill never makes a new, shorter hole out of the rest of an old one.
    * **Candidates** are our holes, inside what the shadow vouches for,
      from the lookback start up to the hole's settled cutoff: our journal
      horizon (`min(now, oldest pending write)`, or for a hole closed by a
      period of ours when the journal can't be asked, that period's start)
      less the source's settle time. A hole still open when the journal
      can't be asked is not a candidate: it may be a backlog, not a hole.
    * **A polled reading** at `t` is copied with coverage `from_at = to_at = t`,
      which vouches for `[t, t + pad)`: only once the part of that claim
      outside our periods is settled and vouched for by the shadow.
    * **A chat minute** `[m, m + 60)` is copied (or, if the shadow vouches
      for it and has no row, recorded as observed silence) only when the
      whole minute is a candidate.
    * **Evidence already here** (a pass that copied and died before
      recording it) is recorded, not copied again; inside a range the
      first backfill imported, our own reading wins over the shadow's
      within half a cadence of it.
    * **A channel the shadow saw offline** (API: working polls, no stream
      and no reading within a cadence before) is recorded in pieces of
      closed, settled holes.

  There is no smallest hole: every positive-length piece counts, and an
  empty or inverted range is never produced.
  """

  @enforce_keys [:pad, :native, :vouched, :from, :holes]
  defstruct @enforce_keys

  @type range :: {DateTime.t(), DateTime.t()}
  @type hole :: %{
          from: integer() | nil,
          to: integer() | nil,
          cutoff: integer(),
          ranges: [{integer(), integer()}]
        }
  @type t :: %__MODULE__{
          pad: integer(),
          native: [{integer(), integer()}],
          vouched: [{integer(), integer()}],
          from: integer(),
          holes: [hole()]
        }

  @minute 60_000_000

  @doc """
  The plan for one channel and source. `native` are our working periods
  (`collector IS NULL`), `shadow` the shadow's, both `{from_at, to_at}`.
  Options: `:from` (lookback start), `:now`, `:settle_s`, `:horizon`:
  the oldest write still waiting in our journal (`nil` when it is empty),
  or `:unavailable`, and `:bound`: the earliest time the other collectors'
  journals may still hold a write for (`nil`: none), which caps every
  cutoff the same way.
  """
  @spec plan([range()], [range()], pos_integer(), keyword()) :: t()
  def plan(native, shadow, pad_s, opts) do
    pad = pad_s * 1_000_000
    native = native |> padded(pad) |> merge()
    vouched = shadow |> padded(pad) |> merge()
    from = us(Keyword.fetch!(opts, :from))
    now = us(Keyword.fetch!(opts, :now))
    settle = Keyword.fetch!(opts, :settle_s) * 1_000_000

    horizon =
      case Keyword.fetch!(opts, :horizon) do
        :unavailable -> :unavailable
        nil -> now
        oldest -> min(now, us(oldest))
      end

    bound = opts |> Keyword.get(:bound) |> then(&(&1 && us(&1) - settle))

    holes =
      for {a, b} <- complement(native),
          b == nil or b > from,
          cutoff = cutoff(horizon, b, now, settle),
          cutoff = if(cutoff && bound, do: min(cutoff, bound), else: cutoff),
          cutoff != nil,
          ranges = intersect({max_lo(a, from), min_hi(b, cutoff)}, vouched),
          ranges != [],
          do: %{from: a, to: b, cutoff: cutoff, ranges: ranges}

    %__MODULE__{pad: pad, native: native, vouched: vouched, from: from, holes: holes}
  end

  # A closed hole, with the journal unknown: the period of ours closing it
  # was written, so everything made before it was.
  defp cutoff(:unavailable, nil, _now, _settle), do: nil
  defp cutoff(:unavailable, b, now, settle), do: min(now, b) - settle
  defp cutoff(horizon, _b, _now, settle), do: horizon - settle

  @doc "Every candidate range, oldest first (what to read from the shadow)."
  @spec ranges(t()) :: [range()]
  def ranges(%__MODULE__{holes: holes}),
    do: for(h <- holes, {a, b} <- h.ranges, do: {dt(a), dt(b)})

  @doc """
  The shadow's reading `times` decided against the times we have (`have`,
  ours or copied) and our periods imported from the shadow (`imported`).
  A time may come with a key, `{t, key}` (the stream it is a reading of).
  A reading counts when it is in a candidate range and its claim
  `[t, t + pad)` is, outside our own periods, vouched for and settled.
  Returns `{copy, cover}`: the readings to copy, and the times to record
  coverage `{t, t}` for: a reading copied or already here (a pass that
  copied it and died before recording it) whose claim imported periods
  don't already vouch for all of.

  Inside a range imported by the first backfill (a period with
  `from < to`, which `Coverage.mark` may then have extended over our own
  outcomes), a reading of ours that isn't one of the shadow's (copied) is
  ours: a shadow reading of the same key within half a cadence of one is
  the same poll, and isn't copied.
  """
  @spec readings(t(), [time], [time], [range()]) :: {[DateTime.t()], [DateTime.t()]}
        when time: DateTime.t() | {DateTime.t(), term()}
  def readings(%__MODULE__{} = plan, times, have, imported) do
    times = times |> Enum.map(&keyed/1) |> Enum.uniq_by(&elem(&1, 0))
    have = Enum.map(have, &keyed/1)
    here = MapSet.new(have, &elem(&1, 0))
    theirs = MapSet.new(times, &elem(&1, 0))
    vouched = imported |> padded(plan.pad) |> merge()
    legacy = for({a, b} <- imported, us(a) < us(b), do: {a, b}) |> padded(plan.pad) |> merge()

    ours =
      for {t, key} <- have, not MapSet.member?(theirs, t), reduce: %{} do
        acc -> Map.update(acc, key, [t], &[t | &1])
      end
      |> Map.new(fn {key, ts} -> {key, :gb_sets.from_list(ts)} end)

    half = div(plan.pad, 2)

    decided =
      for {t, key} <- times,
          hole = Enum.find(plan.holes, &inside?(&1.ranges, t)),
          hole != nil,
          # Past the hole's end the claim is ours (a period of ours starts there).
          claim_end = min_hi(hole.to, t + plan.pad),
          claim_end <= hole.cutoff,
          inside?(plan.vouched, t, claim_end),
          # A match in `for` filters on its value: the boolean is wrapped.
          here = {MapSet.member?(here, t)},
          here == {true} or not (inside?(legacy, t) and near?(ours[key], t, half)),
          do: {t, here == {false}, not inside?(vouched, t, claim_end)}

    {for({t, true, _} <- decided, do: dt(t)), for({t, _, true} <- decided, do: dt(t))}
  end

  defp keyed({%DateTime{} = t, key}), do: {us(t), key}
  defp keyed(%DateTime{} = t), do: {us(t), nil}

  # A time in the set within `half` of `t` (exclusive).
  defp near?(nil, _t, _half), do: false

  defp near?(set, t, half) do
    case :gb_sets.next(:gb_sets.iterator_from(t - half + 1, set)) do
      {x, _} -> x < t + half
      :none -> false
    end
  end

  @doc """
  What to record for a channel the shadow saw offline (the API source:
  working polls and no reading): in each closed, settled hole, every
  candidate range less what imported periods already vouch for, the
  shadow's `streams` (`{started_at, ended_at}`, `nil` while live) and the
  cadence after each of its `readings`, `[t, t + pad)`, as the coverage
  period vouching for it, `{from, max(from, to - pad)}`. What the poll at
  `t` says of that cadence is the reading, copied or not: one left out for
  want of its stream leaves that time a hole, also past the stream's end
  (a stream ended by a poll ends at its last reading). A piece shorter
  than a cadence waits, unless it ends the hole (a later piece would only
  be shorter).
  """
  @spec offline(t(), [range()], [{DateTime.t(), DateTime.t() | nil}], [DateTime.t()]) ::
          [range()]
  def offline(%__MODULE__{pad: pad} = plan, imported, streams, readings) do
    taken =
      merge(
        padded(imported ++ for(t <- readings, do: {t, t}), pad) ++
          for({a, b} <- streams, do: {us(a), if(b, do: us(b), else: :infinity)})
      )

    for %{to: b, cutoff: cutoff, ranges: ranges} <- plan.holes,
        b != nil and b <= cutoff,
        r <- ranges,
        {x, y} <- subtract(r, taken),
        y == b or y - x >= pad,
        do: {dt(x), dt(max(x, y - pad))}
  end

  defp subtract({a, b}, taken) do
    {pieces, rest} =
      Enum.reduce(taken, {[], a}, fn {x, y}, {acc, at} ->
        cond do
          y != :infinity and y <= at -> {acc, at}
          x >= b -> {acc, at}
          x > at -> {[{at, x} | acc], if(y == :infinity, do: b, else: max(at, y))}
          true -> {acc, if(y == :infinity, do: b, else: max(at, y))}
        end
      end)

    Enum.reverse(if rest < b, do: [{rest, b} | pieces], else: pieces)
  end

  @doc "The whole UTC minutes inside candidate ranges, oldest first."
  @spec minutes(t()) :: [DateTime.t()]
  def minutes(%__MODULE__{holes: holes}) do
    for h <- holes,
        {a, b} <- h.ranges,
        first = ceil_minute(a),
        last = floor_minute(b) - @minute,
        first <= last,
        m <- first..last//@minute,
        do: dt(m)
  end

  @doc """
  The chat decision over candidate `minutes`. `shadow` and `local` map the
  minutes each side has a row for to its message count; `imported`
  are our coverage periods imported from the shadow. Returns the minutes
  to copy (the shadow's row where we have none: a minute recorded as
  quiet is revisited) and the coverage to record, `{first, last}`, joined
  only when consecutive, for minutes not yet imported: copied, quiet on
  both sides, or with our row equal to the shadow's (a pass that copied it
  and died before recording it). Our row that differs (a minute we heard
  part of) is ours and not recorded.
  """
  @spec chat([DateTime.t()], %{DateTime.t() => integer()}, %{DateTime.t() => integer()}, [
          range()
        ]) :: {[DateTime.t()], [range()]}
  def chat(minutes, shadow, local, imported) do
    shadow = Map.new(shadow, fn {m, n} -> {us(m), n} end)
    local = Map.new(local, fn {m, n} -> {us(m), n} end)
    imported = Enum.map(imported, fn {a, b} -> {us(a), us(b)} end)

    decided =
      for m <- Enum.map(minutes, &us/1) do
        done? = Enum.any?(imported, fn {a, b} -> a <= m and m <= b end)

        {copy?, heard?} =
          case {Map.fetch(local, m), Map.fetch(shadow, m)} do
            {{:ok, n}, {:ok, n}} -> {false, true}
            {{:ok, _}, _} -> {false, false}
            {:error, {:ok, _}} -> {true, true}
            {:error, :error} -> {false, true}
          end

        {m, copy?, heard? and not done?}
      end

    copy = for {m, true, _} <- decided, do: dt(m)

    runs =
      decided
      |> Enum.reduce([], fn
        {m, _, true}, [{first, last} | rest] when last + @minute == m -> [{first, m} | rest]
        {m, _, true}, acc -> [{m, m} | acc]
        {_, _, false}, acc -> [:break | acc]
      end)
      |> Enum.reject(&(&1 == :break))
      |> Enum.reverse()
      |> Enum.map(fn {a, b} -> {dt(a), dt(b)} end)

    {copy, runs}
  end

  @doc "Overlapping or touching ranges joined, sorted."
  @spec merge([{integer(), integer()}]) :: [{integer(), integer()}]
  def merge(ranges) do
    ranges
    |> Enum.sort()
    |> Enum.reduce([], fn
      {a, b}, [{pa, pb} | rest] when a <= pb -> [{pa, max(pb, b)} | rest]
      r, acc -> [r | acc]
    end)
    |> Enum.reverse()
  end

  defp padded(periods, pad), do: for({a, b} <- periods, do: {us(a), us(b) + pad})

  # The holes between merged periods; nil is unbounded.
  defp complement(periods) do
    {holes, last} =
      Enum.reduce(periods, {[], nil}, fn {a, b}, {acc, prev} -> {[{prev, a} | acc], b} end)

    Enum.reverse([{last, nil} | holes])
  end

  defp intersect({a, b}, periods) do
    for {pa, pb} <- periods, x = max(a, pa), y = min(b, pb), x < y, do: {x, y}
  end

  defp inside?(ranges, t), do: Enum.any?(ranges, fn {a, b} -> a <= t and t < b end)
  defp inside?(ranges, x, y), do: Enum.any?(ranges, fn {a, b} -> a <= x and y <= b end)

  defp max_lo(nil, x), do: x
  defp max_lo(a, x), do: max(a, x)
  defp min_hi(nil, x), do: x
  defp min_hi(b, x), do: min(b, x)

  defp ceil_minute(t), do: -floor_minute(-t)
  defp floor_minute(t), do: Integer.floor_div(t, @minute) * @minute

  defp us(%DateTime{} = t), do: DateTime.to_unix(t, :microsecond)
  defp dt(us), do: DateTime.from_unix!(us, :microsecond)
end
