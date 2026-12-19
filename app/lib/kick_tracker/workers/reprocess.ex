defmodule KickTracker.Workers.Reprocess do
  @moduledoc """
  Admin reprocessing (project.md §13.8), run by the collector (the web
  role writes no collected data):

    * `%{"kind" => "rollups", "from", "to"}`: recomputes `hourly_stats`
      for the range and `stream_stats` for streams overlapping it (and any
      `"stream_ids"` given, after a correction or a backfill; one gone
      since is left out). With a `"channel_id"` (the backfill's jobs),
      only that channel's hours and streams;
    * `%{"kind" => "replay", "from", "to", "channel_id"}`: runs stored
      `webhook_events` through the current handlers again: facts are
      upserts, so existing rows stay as they are and missing ones appear;
      stream status and metadata go to the channel's process, whose rules
      don't depend on arrival order. When it is done it queues the
      `"rollups"` job for the same range (a minute later, so the channel
      processes have applied what they were sent): facts replayed into
      the past reach `hourly_stats` and `stream_stats` even beyond the
      nightly job's two days, and never before they are written.
  """

  use Oban.Worker, queue: :kick, max_attempts: 3

  import Ecto.Query
  require Logger

  alias KickTracker.{Events, Repo, Rollups, Tracking}
  alias KickTracker.Events.{Handlers, WebhookEvent}

  @doc "Queues a job; returns the Oban insert result."
  def enqueue(args), do: args |> new() |> Oban.insert()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"kind" => "rollups"} = args}) do
    named_ids = Map.get(args, "stream_ids", [])
    channel_id = args["channel_id"]
    # A correction's job (no channel) covers its streams' readings; a
    # backfill job's span is exactly what it copied.
    {from, to} = if channel_id, do: range(args), else: args |> range() |> widen(named_ids)
    Rollups.hourly(from, to, channel_id)

    overlapping =
      from s in "streams",
        where: s.started_at <= ^to and (is_nil(s.ended_at) or s.ended_at >= ^from),
        select: s.id

    overlapping =
      if channel_id,
        do: where(overlapping, [s], s.channel_id == ^channel_id),
        else: overlapping

    named = from s in "streams", where: s.id in ^named_ids, select: s.id
    ids = Repo.all(overlapping) ++ Repo.all(named)
    # A part of a merged stream changes its root's figures too.
    (ids ++ Rollups.roots(ids)) |> Enum.uniq() |> Enum.each(&Rollups.stream_stats/1)
    Logger.info("reprocess: rollups from #{from} to #{to}, #{length(ids)} streams")
    :ok
  end

  def perform(%Oban.Job{args: %{"kind" => "replay"} = args}) do
    {from, to} = range(args)
    channel = args["channel_id"] && KickTracker.Channels.get!(args["channel_id"])

    query =
      from e in WebhookEvent,
        where: e.occurred_at >= ^from and e.occurred_at < ^to,
        # Redacted for a deletion request: never replayed.
        where: is_nil(e.redacted_at),
        order_by: [asc: e.occurred_at]

    query =
      if channel,
        do: where(query, [e], e.broadcaster_user_id == ^channel.kick_user_id),
        else: query

    Repo.transaction(
      fn ->
        query
        |> Repo.stream(max_rows: 500)
        |> Stream.map(&Events.to_envelope/1)
        |> Stream.chunk_every(500)
        |> Enum.each(fn batch ->
          Handlers.write_facts(batch)
          Tracking.dispatch(Enum.filter(batch, &Handlers.channel_state?/1))
        end)
      end,
      timeout: :infinity
    )

    {:ok, _} =
      %{"kind" => "rollups", "from" => args["from"], "to" => args["to"]}
      |> new(schedule_in: 60)
      |> Oban.insert()

    :ok
  end

  defp range(%{"from" => from, "to" => to}) do
    {:ok, from, _} = DateTime.from_iso8601(from)
    {:ok, to, _} = DateTime.from_iso8601(to)
    {from, to}
  end

  # Every hour holding a reading of a correction's streams: a reading copied
  # from the shadow may lie past its stream's end (project.md §10.5), and
  # the correction changes that hour's figures too.
  defp widen(range, []), do: range

  defp widen({from, to}, ids) do
    %{rows: [[first, last]]} =
      Repo.query!(
        """
        SELECT min(v.observed_at), max(v.observed_at)
        FROM streams s JOIN viewer_samples v ON v.channel_id = s.channel_id AND v.stream_id = s.id
        WHERE s.id = ANY($1)
        """,
        [ids],
        timeout: :timer.minutes(30)
      )

    {Enum.min([from, first || from], DateTime), Enum.max([to, last || to], DateTime)}
  end

  # A stuck job gives its slot back.
  @impl Oban.Worker
  def timeout(_job), do: :timer.hours(2)
end
