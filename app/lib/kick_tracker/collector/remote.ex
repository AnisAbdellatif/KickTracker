defmodule KickTracker.Collector.Remote do
  @moduledoc """
  A short-lived connection to the other side's database (project.md
  §10.5): the primary side reading the shadow's data to fill its gaps, the
  shadow reading the primary's channel list and removals. Over a private
  network, with a read-only user; never through the Repo.
  """

  @type query :: (String.t(), list() -> list())

  # How long one query may take.
  @query_ms 60_000

  @doc """
  Connects to `url` (an `ecto://` URL), runs `fun` with a query function
  `(sql, params) -> rows`, and disconnects. `{:ok, result}`, or `{:error,
  reason}` when the other side can't be reached or a query fails.
  """
  @spec with_conn(String.t(), (query() -> term())) :: {:ok, term()} | {:error, term()}
  def with_conn(url, fun), do: connect(url, &fun.(query(&1)))

  @doc """
  As `with_conn/2`, with every query in one read-only REPEATABLE READ
  transaction on one connection, so all of them read the same snapshot. A
  connection lost on the way is not replaced: the query that finds it gone
  fails, and so does every one after it. `fun` has ten minutes in all, a
  backfill pass's own limit; past them the connection is closed.
  """
  @spec snapshot(String.t(), (query() -> term())) :: {:ok, term()} | {:error, term()}
  def snapshot(url, fun) do
    connect(url, fn conn ->
      {:ok, result} =
        Postgrex.transaction(
          conn,
          fn tx ->
            Postgrex.query!(tx, "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY", [])
            # A query's own time limit doesn't count inside a transaction: the server's does.
            Postgrex.query!(tx, "SET LOCAL statement_timeout = #{@query_ms}", [])
            fun.(query(tx))
          end,
          timeout: :timer.minutes(10)
        )

      result
    end)
  end

  defp query(conn),
    do: fn sql, params -> Postgrex.query!(conn, sql, params, timeout: @query_ms).rows end

  defp connect(url, fun) do
    opts =
      url
      |> Ecto.Repo.Supervisor.parse_url()
      |> Keyword.merge(pool_size: 1, connect_timeout: 10_000, queue_target: 5_000)

    {:ok, conn} = Postgrex.start_link(opts)

    try do
      {:ok, fun.(conn)}
    rescue
      error -> {:error, error}
    catch
      :exit, reason -> {:error, reason}
    after
      Process.unlink(conn)
      GenServer.stop(conn, :normal)
    end
  end
end
