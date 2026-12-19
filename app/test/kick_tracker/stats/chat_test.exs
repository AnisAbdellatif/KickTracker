defmodule KickTracker.Stats.ChatTest do
  # Not async: writes hypertables (see StatsTest).
  use KickTracker.DataCase, async: false

  import KickTracker.Fixtures
  alias KickTracker.Stats

  @m ~U[2026-01-05 20:00:00.000000Z]

  defp u(messages, first, last),
    do: %{messages: messages, first_at: DateTime.add(@m, first), last_at: DateTime.add(@m, last)}

  test "minutes, their chatters, and per-stream totals; a late message is added, not doubled" do
    c = channel!()
    stream = Stats.apply_stream(c.id, {:open, ~U[2026-01-05 19:00:00.000000Z]})

    Stats.write_chat(c.id, [
      %{minute: @m, stream_id: stream, users: %{1 => u(2, 1, 30), 2 => u(1, 10, 10)}},
      %{minute: DateTime.add(@m, 60), stream_id: stream, users: %{1 => u(1, 65, 65)}}
    ])

    # A message that arrived after its minute was written.
    Stats.write_chat(c.id, [
      %{minute: @m, stream_id: stream, users: %{3 => u(1, 50, 50), 1 => u(1, 40, 40)}}
    ])

    assert [%{messages: 5, chatters: 3, stream_id: ^stream}, %{messages: 1, chatters: 1}] =
             rows("chat_minutes", ["minute"])

    assert [%{user_id: 1, messages: 4, first_at: f, last_at: l}, %{user_id: 2}, %{user_id: 3}] =
             rows("chat_stream_users", ["user_id"])

    assert {f, l} == {DateTime.add(@m, 1), DateTime.add(@m, 65)}
  end

  test "offline chat is counted, with no stream" do
    c = channel!()
    Stats.write_chat(c.id, [%{minute: @m, stream_id: nil, users: %{1 => u(1, 1, 1)}}])
    assert [%{stream_id: nil, messages: 1}] = rows("chat_minutes", ["minute"])
    assert rows("chat_stream_users", ["user_id"]) == []
  end

  describe "a minute counted elsewhere (insert_chat/2)" do
    setup do
      c = channel!()
      stream = Stats.apply_stream(c.id, {:open, ~U[2026-01-05 19:00:00.000000Z]})
      # Three chatters counted there; two of them removed since.
      minute = %{
        minute: @m,
        stream_id: stream,
        messages: 7,
        chatters: 3,
        users: %{1 => u(2, 0, 59)}
      }

      Stats.insert_chat(c.id, [minute])
      %{c: c, stream: stream, minute: minute}
    end

    defp chat do
      for table <- ~w(chat_minutes chat_minute_users chat_stream_users),
          do: Repo.query!("SELECT * FROM #{table} ORDER BY 1, 2").rows
    end

    test "is inserted with its totals as counted there", %{stream: stream} do
      assert [%{messages: 7, chatters: 3, stream_id: ^stream}] = rows("chat_minutes", ["minute"])
      assert [%{user_id: 1, messages: 2}] = rows("chat_minute_users", ["user_id"])
      assert [%{user_id: 1, messages: 2}] = rows("chat_stream_users", ["user_id"])
    end

    test "is never added to a minute we have: the call raises, and its transaction rolls back",
         %{c: c, minute: minute} do
      before = chat()

      # The same again, another chatter of the minute, a minute of our own.
      Stats.write_chat(c.id, [
        %{minute: DateTime.add(@m, 60), stream_id: nil, users: %{1 => u(1, 61, 61)}}
      ])

      ours = %{
        minute
        | minute: DateTime.add(@m, 60),
          stream_id: nil,
          users: %{2 => u(1, 60, 119)}
      }

      native = chat()
      assert native != before

      for again <- [minute, %{minute | users: %{2 => u(1, 0, 59)}}, ours] do
        assert_raise RuntimeError, ~r/there already/, fn ->
          Repo.transaction(fn -> Stats.insert_chat(c.id, [again]) end)
        end

        assert chat() == native
      end
    end
  end

  test "chat_minute_users is dropped after 90 days" do
    %{rows: [[config]]} =
      Repo.query!(
        "SELECT config FROM timescaledb_information.jobs WHERE hypertable_name = 'chat_minute_users' AND proc_name = 'policy_retention'"
      )

    assert config["drop_after"] =~ "90 days"
  end
end
