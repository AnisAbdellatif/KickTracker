defmodule KickTracker.TransferLockTest do
  @moduledoc """
  An import and the backfill at once, on two real connections outside the
  test sandbox, each in a transaction rolled back after: both take the
  privacy lock before any `kick_users` row, so neither waits on the other
  in a cycle.
  """

  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias KickTracker.{KickUsers, Privacy, Repo, Transfer}

  @user 82_007_007

  defp isolated(fun) do
    Sandbox.unboxed_run(Repo, fn ->
      try do
        Repo.transaction(fn -> Repo.rollback({:done, fun.()}) end)
      rescue
        e in Postgrex.Error -> e.postgres.code
      end
    end)
  end

  # Holds the import just after it read the removal list, its users
  # inserted in the order it used to take: the backfill comes in between.
  def hold(_event, _measure, %{query: "SELECT r.kick_user_id FROM removals" <> _}, parent) do
    send(parent, {:import_at_users, self()})

    receive do
      :go -> :ok
    after
      5_000 -> :ok
    end
  end

  def hold(_event, _measure, _meta, _parent), do: :ok

  @tag :tmp_dir
  test "an import and the backfill don't deadlock on the privacy lock", %{tmp_dir: dir} do
    manifest =
      Transfer.manifest(%{
        exported_at: DateTime.utc_now(),
        site_name: "test",
        schema_version: 1,
        scope: :data,
        from: nil,
        to: nil,
        channels: [],
        removed_channels: [],
        rows: %{"removals" => 1, "kick_users" => 1}
      })

    path = Path.join(dir, "in.zip")

    {:ok, _} =
      :zip.create(String.to_charlist(path), [
        {~c"manifest.json", Jason.encode!(manifest)},
        {~c"removals.csv",
         "kind,kick_user_id,removed_at\nuser,#{@user},2026-12-01 00:00:00+00\n"},
        {~c"kick_users.csv", "id,username,seen_at\n#{@user},someone,2026-11-30 00:00:00+00\n"}
      ])

    :ok =
      :telemetry.attach(__MODULE__, [:kick_tracker, :repo, :query], &__MODULE__.hold/4, self())

    on_exit(fn -> :telemetry.detach(__MODULE__) end)

    import =
      Task.async(fn -> isolated(fn -> Transfer.Import.run(path, Path.join(dir, "out")) end) end)

    # Without the lock first, the import holds the user's row here.
    pid =
      receive do
        {:import_at_users, pid} -> pid
      after
        2_000 -> nil
      end

    backfill =
      Task.async(fn ->
        isolated(fn ->
          Privacy.lock!()
          KickUsers.upsert([{@user, "someone", DateTime.utc_now()}])
        end)
      end)

    Process.sleep(200)
    if pid, do: send(pid, :go)

    outcomes = [Task.await(import, 10_000), Task.await(backfill, 10_000)]
    refute :deadlock_detected in outcomes
    assert [{:error, {:done, _}}, {:error, {:done, _}}] = outcomes
  end
end
