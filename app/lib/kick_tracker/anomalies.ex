defmodule KickTracker.Anomalies do
  @moduledoc """
  Audience anomalies for the admin pages (project.md §19.4): each stream's
  findings from `Metrics.Anomalies`, against the channel's own earlier
  streams. Read-only, and computed when asked: nothing is stored, so a
  change to the rules shows at once on every stream.

  A stream's baseline is its channel's `@baseline_streams` streams before
  it that have ended and aren't excluded (an admin excluded them as not
  representative). Streams merged into another count as part of it.
  """

  alias KickTracker.Channels.Channel
  alias KickTracker.Metrics.Anomalies, as: Rules
  alias KickTracker.Metrics.Coverage
  alias KickTracker.{Repo, Reports, Series}

  @baseline_streams 30
  # The chat source's cadence, as `Series` pads it.
  @chat_pad_s 60

  @type result :: %{
          stream: map(),
          profile: Rules.profile(),
          baseline: Rules.baseline(),
          findings: [Rules.finding()],
          level: :none | :some | :several
        }

  @doc "A channel's latest `limit` streams with their findings, newest first."
  @spec channel_streams(Channel.t(), pos_integer()) :: [result()]
  def channel_streams(%Channel{} = channel, limit \\ 30) do
    streams =
      channel
      |> streams_for(limit: limit + @baseline_streams)
      |> Enum.reverse()

    skip = max(length(streams) - limit, 0)

    streams
    |> evaluate(channel, skip)
    |> Enum.reverse()
  end

  @doc """
  What was found across `channels`, most recent first: every finding in
  each channel's latest `per_channel` streams, with its channel and
  stream. `live?` says whether any of those streams is still live (its
  findings can still change, and new ones appear).
  """
  @spec recent([Channel.t()], pos_integer()) :: %{
          findings: [%{channel: Channel.t(), stream: map(), finding: Rules.finding()}],
          live?: boolean()
        }
  def recent(channels, per_channel \\ 20) do
    results =
      channels
      |> Task.async_stream(
        fn c -> {c, channel_streams(c, per_channel)} end,
        max_concurrency: min(4, System.schedulers_online()),
        timeout: :infinity,
        ordered: false
      )
      |> Enum.flat_map(fn {:ok, {c, rs}} -> Enum.map(rs, &{c, &1}) end)

    %{
      findings:
        for({c, r} <- results, f <- r.findings, do: %{channel: c, stream: r.stream, finding: f})
        |> Enum.sort_by(& &1.finding.from, {:desc, DateTime}),
      live?: Enum.any?(results, fn {_, r} -> is_nil(r.stream.ended_at) end)
    }
  end

  @doc "One stream's findings, or nil when there is no such stream."
  @spec stream(Channel.t(), integer()) :: result() | nil
  def stream(%Channel{} = channel, stream_id) do
    case Reports.stream(stream_id) do
      %{channel_id: id, merged_into: nil} = stream when id == channel.id ->
        streams =
          channel
          |> streams_for(
            to: DateTime.add(stream.started_at, 1),
            limit: @baseline_streams + 1
          )
          |> Enum.reverse()

        skip = Enum.find_index(streams, &(&1.id == stream_id)) || 0

        streams
        |> evaluate(channel, skip)
        |> Enum.find(&(&1.stream.id == stream_id))

      _ ->
        nil
    end
  end

  # Streams oldest first: each one's result, with the baseline of the
  # streams before it. Baseline-only streams (before `skip_findings`) only
  # need their profile.
  defp evaluate([], _channel, _skip_findings), do: []

  defp evaluate(streams, channel, skip_findings) do
    inputs = inputs(channel, streams)

    streams
    |> Enum.zip(inputs)
    |> Enum.with_index()
    |> Enum.map_reduce([], fn {{stream, input}, idx}, earlier ->
      {result, profile} =
        if idx < skip_findings do
          {nil, Rules.profile(input)}
        else
          baseline = Rules.baseline(Enum.take(earlier, @baseline_streams))
          {profile, findings} = Rules.analyze(input, baseline)

          result = %{
            stream: stream,
            profile: profile,
            baseline: baseline,
            findings: findings,
            level: Rules.level(findings)
          }

          {result, profile}
        end

      # Only ended, representative streams make the baseline.
      earlier =
        if stream.ended_at && not stream.excluded?, do: [profile | earlier], else: earlier

      {result, earlier}
    end)
    |> elem(0)
    |> Enum.reject(&is_nil/1)
  end

  # Only the stream fields `Anomalies` reads, skipping `Reports.streams`'s
  # per-stream category scan over `viewer_samples`.
  defp streams_for(%Channel{id: id}, opts) do
    to = opts[:to] || DateTime.add(DateTime.utc_now(), 1, :day)
    limit = opts[:limit] || 500

    Repo.query!(
      """
      SELECT s.id, s.started_at,
             CASE WHEN s.ended_at IS NULL OR mg.open THEN NULL ELSE greatest(s.ended_at, mg.last_end) END,
             st.hours_watched, st.follows,
             (s.id IN (SELECT stream_id FROM excluded_streams))
      FROM streams s
      LEFT JOIN stream_stats st ON st.stream_id = s.id
      LEFT JOIN LATERAL (
        SELECT max(os.ended_at) AS last_end, bool_or(os.ended_at IS NULL) AS open
        FROM merge_groups g JOIN streams os ON os.id = g.stream_id WHERE g.root_id = s.id
      ) mg ON true
      WHERE s.channel_id = $1 AND s.started_at < $2
        AND s.id NOT IN (SELECT other_stream_id FROM merged_streams)
      ORDER BY s.started_at DESC
      LIMIT $3
      """,
      [id, to, limit]
    ).rows
    |> Enum.map(fn [sid, started, ended, hw, follows, excluded] ->
      %{
        id: sid,
        started_at: started,
        ended_at: ended,
        hours_watched: hw,
        follows: follows,
        excluded?: excluded
      }
    end)
  end

  # What the rules read, for each stream, from a few queries over the
  # whole range.
  defp inputs(channel, streams) do
    now = DateTime.utc_now()
    from = hd(streams).started_at

    to =
      streams
      |> Enum.map(&(&1.ended_at || now))
      |> Enum.max(DateTime)
      |> DateTime.add(60)

    ids = Enum.map(streams, & &1.id)
    samples = samples(channel.id, ids, from, to)
    chat = chat(channel.id, from, to)
    periods = Series.periods(channel.id, "chat", from, to)
    hosts = hosts(channel.id, from, to)
    previous_ends = [nil | Enum.map(streams, & &1.ended_at)]

    streams
    |> Enum.zip(previous_ends)
    |> Enum.map(fn {s, previous_ended_at} ->
      until = s.ended_at || DateTime.utc_now()

      %{
        started_at: s.started_at,
        ended_at: s.ended_at,
        viewers: Map.get(samples, s.id, []),
        chat: chat,
        chat_gaps: Coverage.gaps(periods, s.started_at, until, @chat_pad_s),
        hosts: hosts,
        follows: s.follows,
        hours_watched: s.hours_watched,
        previous_ended_at: previous_ended_at
      }
    end)
  end

  # Viewer readings by stream; a merged part's readings go to its root.
  defp samples(channel_id, ids, from, to) do
    Repo.query!(
      """
      SELECT coalesce(g.root_id, v.stream_id), v.observed_at, v.viewers
      FROM viewer_samples v
      LEFT JOIN merge_groups g ON g.stream_id = v.stream_id AND g.root_id <> v.stream_id
      WHERE v.channel_id = $1 AND v.observed_at >= $2 AND v.observed_at < $3
        AND coalesce(g.root_id, v.stream_id) = ANY($4)
      """,
      [channel_id, from, to, ids]
    ).rows
    |> Enum.group_by(&hd/1, fn [_, at, v] -> {at, v} end)
  end

  defp chat(channel_id, from, to) do
    Repo.query!(
      """
      SELECT extract(epoch FROM minute)::bigint, chatters FROM chat_minutes
      WHERE channel_id = $1 AND minute >= $2 AND minute < $3
      """,
      [channel_id, DateTime.add(from, -60), to]
    ).rows
    |> Map.new(fn [minute, chatters] -> {minute, chatters} end)
  end

  defp hosts(channel_id, from, to) do
    Repo.query!(
      """
      SELECT occurred_at, kind FROM channel_events
      WHERE channel_id = $1 AND kind IN ('hosted_by', 'hosting')
        AND occurred_at >= $2 AND occurred_at < $3
      """,
      [channel_id, DateTime.add(from, -600), to]
    ).rows
    |> Enum.map(fn
      [at, "hosted_by"] -> {at, :hosted_by}
      [at, "hosting"] -> {at, :hosting}
    end)
  end
end
