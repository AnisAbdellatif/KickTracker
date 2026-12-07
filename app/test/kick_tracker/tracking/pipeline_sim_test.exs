defmodule KickTracker.Tracking.PipelineSimTest do
  @moduledoc """
  Collection against the fake Kick: adding channels, polling, sessions,
  subscriber totals, token expiry, webhook subscriptions, and a Kick that
  doesn't answer.
  """

  use KickTracker.SimCase
  @moduletag :capture_log

  import KickTracker.Fixtures
  alias KickTracker.{Channels, Stats}
  alias KickTracker.Kick.API
  alias KickTracker.Tracking.{ChannelServer, Manager}
  alias KickTracker.Workers.SubscriptionSync

  setup do
    start_sim([
      [slug: "livestreamer", schedule: :always, peak_viewers: 500],
      [slug: "offlinestreamer", schedule: :never]
    ])

    start_collector()
    {:ok, live} = Channels.add("livestreamer")
    {:ok, off} = Channels.add("offlinestreamer")
    Manager.sync()
    %{live: live, off: off}
  end

  test "each poll sends one aggregated live broadcast with the live channels' viewers",
       %{live: live, off: off} do
    Phoenix.PubSub.subscribe(KickTracker.PubSub, KickTracker.Tracking.live_topic())
    poll()
    assert_receive {:live, %{viewers: viewers}}
    assert is_integer(viewers[live.id])
    refute Map.has_key?(viewers, off.id)
  end

  test "an unknown slug can't be added", _ do
    assert Channels.add("nosuchstreamer") == {:error, :not_found}
  end

  test "a poll opens the live channel's stream, with Kick's own start, and samples it",
       %{live: live, off: off} do
    poll(channels: true)
    %{open_stream: started_at} = ChannelServer.info(live.kick_user_id)

    kick_start =
      Sim.Server.scenario()
      |> Sim.Scenario.channel("livestreamer")
      |> Sim.Schedule.stream_at(Sim.Server.now())
      |> Map.fetch!(:started_at)

    assert DateTime.compare(started_at, kick_start) == :eq
    assert %{open_stream: nil, streams: []} = ChannelServer.info(off.kick_user_id)

    assert [%{channel_id: id, viewers: v}] = rows("viewer_samples", ["observed_at"])
    assert id == live.id and v > 0

    # Subscriber totals for both, live or not; coverage for both.
    assert rows("subscriber_samples", ["channel_id"]) |> Enum.map(& &1.channel_id) |> Enum.sort() ==
             Enum.sort([live.id, off.id])

    assert rows("coverage", ["id"])
           |> Enum.filter(&(&1.source in ["api", "subscribers"]))
           |> Enum.map(&{&1.source, &1.ok})
           |> Enum.frequencies() == %{{"api", true} => 2, {"subscribers", true} => 2}

    # The stream's start asks for a follower reading, which the source
    # makes a second later on its own: waited for, not raced.
    assert eventually(fn ->
             rows("coverage", ["id"])
             |> Enum.any?(&(&1.source == "followers" and &1.channel_id == live.id and &1.ok))
           end)

    # The poll's title and category are the stream's first values.
    assert {%{"title" => title, "category" => _}, _} =
             Stats.current_values(Stats.stream_id!(live.id, started_at))

    assert is_binary(title)
  end

  test "an expired token is replaced without losing the poll", %{live: live} do
    poll()
    Sim.Server.expire_tokens()
    poll()

    assert length(rows("viewer_samples", ["observed_at"])) == 2
    assert [%{channel_id: id}] = rows("streams", ["id"])
    assert id == live.id
  end

  test "Kick not answering is a recorded gap, never zero or offline", %{live: live} do
    poll()
    config = Application.get_env(:kick_tracker, :kick)
    Application.put_env(:kick_tracker, :kick, Keyword.put(config, :api_url, "http://127.0.0.1:1"))
    poll()
    Application.put_env(:kick_tracker, :kick, config)

    assert [%{viewers: _}] = rows("viewer_samples", ["observed_at"])
    assert %{open_stream: %DateTime{}} = ChannelServer.info(live.kick_user_id)

    assert rows("coverage", ["id"])
           |> Enum.filter(&(&1.channel_id == live.id and &1.source == "api"))
           |> Enum.map(& &1.ok) == [true, false]
  end

  test "a reading no channel process was there to write is a gap, not coverage", %{live: live} do
    # The channel's processes are down (restarting, quarantined) during a
    # poll that worked. Before, the whole batch was recorded as covered.
    sup = KickTracker.Tracking.whereis({:channel_sup, live.id})
    DynamicSupervisor.terminate_child(KickTracker.Tracking.ChannelsSupervisor, sup)
    poll()

    assert rows("viewer_samples", ["observed_at"]) == []
    assert Enum.filter(rows("coverage", ["id"]), &(&1.channel_id == live.id)) == []
  end

  test "webhook subscriptions follow the tracked set, and come back if Kick drops them",
       %{off: off} do
    :ok = SubscriptionSync.perform(%Oban.Job{})
    {:ok, subs} = API.subscriptions()
    assert length(subs) == 2 * length(SubscriptionSync.events())

    # Kick cancels one; the next sync restores it.
    :ok = API.unsubscribe([hd(subs)["id"]])
    :ok = SubscriptionSync.perform(%Oban.Job{})
    {:ok, subs} = API.subscriptions()
    assert length(subs) == 2 * length(SubscriptionSync.events())

    # A channel no longer tracked loses its subscriptions and its process.
    {:ok, _} = Channels.set_active(off, false)
    Manager.sync()
    :ok = SubscriptionSync.perform(%Oban.Job{})
    {:ok, subs} = API.subscriptions()
    assert Enum.all?(subs, &(&1["broadcaster_user_id"] != off.kick_user_id))
    assert length(subs) == length(SubscriptionSync.events())
    assert eventually(fn -> ChannelServer.whereis(off.kick_user_id) == nil end)
  end

  test "a sync removes more subscriptions than one request takes", %{live: live, off: off} do
    # What a fresh instance on an app with a previous instance's
    # subscriptions sees: hundreds to remove at once.
    for user_id <- 1..20, do: {:ok, _} = API.subscribe(user_id, SubscriptionSync.events())
    {:ok, subs} = API.subscriptions()
    assert length(subs) > 100

    :ok = SubscriptionSync.perform(%Oban.Job{})
    {:ok, subs} = API.subscriptions()

    assert length(subs) == 2 * length(SubscriptionSync.events())

    assert subs |> Enum.map(& &1["broadcaster_user_id"]) |> Enum.uniq() |> Enum.sort() ==
             Enum.sort([live.kick_user_id, off.kick_user_id])
  end
end

defmodule KickTracker.Tracking.FollowersSimTest do
  @moduledoc "Follower readings from the fake Kick's v2, by the followers source."

  use KickTracker.SimCase
  @moduletag :capture_log
  use Oban.Testing, repo: KickTracker.Repo

  import KickTracker.Fixtures
  alias KickTracker.Channels
  alias KickTracker.Collector.Sources.Followers
  alias KickTracker.Workers.FollowerPoll

  setup do
    start_sim([
      [slug: "livestreamer", schedule: :always],
      [slug: "offlinestreamer", schedule: :never]
    ])

    start_collector()
    :ok
  end

  test "adding a channel asks for a reading, which stores the total and learns the chatroom" do
    {:ok, c} = Channels.add("livestreamer")
    assert_enqueued(worker: FollowerPoll, args: %{channel_id: c.id, reason: "added"})

    # The job, run where collection runs, hands the request to the source.
    :ok = perform_job(FollowerPoll, %{channel_id: c.id, reason: "added"})
    run_source(Followers)

    sim = Sim.Scenario.channel(Sim.Server.scenario(), "livestreamer")
    assert [%{followers: n}] = rows("follower_samples", ["observed_at"])
    assert n == Sim.Curve.followers(sim, Sim.Server.now()) or n > 0
    assert Channels.get!(c.id).chatroom_id == sim.chatroom_id
    assert Channels.get!(c.id).kick_channel_id == sim.channel_id
    # (Learning the chatroom starts the chat, which has coverage of its own.)
    assert [%{ok: true}] = rows("coverage", ["id"]) |> Enum.filter(&(&1.source == "followers"))
  end

  test "v2 failing is a gap, not a zero, and isn't retried at every cycle" do
    {:ok, c} = Channels.add("livestreamer")
    config = Application.get_env(:kick_tracker, :kick)
    Application.put_env(:kick_tracker, :kick, Keyword.put(config, :v2_url, "http://127.0.0.1:1"))
    Followers.request(c.id, :test)
    run_source(Followers)
    run_source(Followers)
    Application.put_env(:kick_tracker, :kick, config)

    assert rows("follower_samples", ["observed_at"]) == []
    assert [%{source: "followers", ok: false}] = rows("coverage", ["id"])
  end

  test "the schedule: live channels every 15 minutes, offline ones daily" do
    {:ok, live} = Channels.add("livestreamer")
    {:ok, off} = Channels.add("offlinestreamer")
    now = DateTime.utc_now()

    for {c, ago} <- [{live, 20 * 60}, {off, 3 * 3600}] do
      KickTracker.Stats.insert_samples("follower_samples", [
        %{channel_id: c.id, observed_at: DateTime.add(now, -ago), followers: 1}
      ])
    end

    KickTracker.Tracking.Manager.sync()
    poll()
    run_source(Followers)

    count = fn c ->
      Enum.count(rows("follower_samples", ["observed_at"]), &(&1.channel_id == c.id))
    end

    assert count.(live) == 2
    assert count.(off) == 1
  end
end

defmodule KickTracker.Tracking.ChatSimTest do
  @moduledoc "Chat from the fake Kick's realtime server, through the socket, into the chat tables."

  use KickTracker.SimCase
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import KickTracker.Fixtures
  alias KickTracker.Channels
  alias KickTracker.Tracking.{ChannelServer, ChatSocket, Manager}

  setup context do
    start_sim([[slug: "livestreamer", schedule: :always]], Map.get(context, :sim, []))
    start_collector()
    {:ok, c} = Channels.add("livestreamer")
    sim = Sim.Scenario.channel(Sim.Server.scenario(), "livestreamer")
    Manager.sync()
    # The chatroom id arrives after the channel's processes started (in
    # production, from the first follower reading): the socket connects then.
    # The channel id is known already, so no follower poll moves the
    # socket mid-test.
    c =
      Channels.put_ids(
        c,
        if(context[:channel_id_unknown], do: nil, else: sim.channel_id),
        sim.chatroom_id
      )

    Channels.announce(c)
    poll()
    socket = KickTracker.Tracking.whereis({:chat, c.id})
    assert eventually(fn -> ChatSocket.subscribed?(socket) end)
    %{channel: c, socket: socket, sim: sim}
  end

  # A publication on one of the channel's feeds, as Kick sends it.
  defp publish(feed, name, data),
    do: Sim.Realtime.Hub.broadcast(feed, [Sim.Realtime.Socket.publication(feed, name, data)])

  defp say(sender, text \\ "hello"),
    do: sim_ctl(:post, "/channels/livestreamer/chat", %{"content" => text, "sender_id" => sender})

  defp flush(c) do
    pid = ChannelServer.whereis(c.kick_user_id)
    ChannelServer.flush_chat_now(pid, DateTime.add(DateTime.utc_now(), 600))
  end

  # The fake Kick's own audience chats too; these senders are the test's.
  @a 990_000_101
  @b 990_000_102

  defp mine(table, key),
    do: rows(table, [key]) |> Enum.filter(&(&1.user_id in [@a, @b]))

  test "messages become per-minute counts inside the open stream, and no text is stored",
       %{channel: c} do
    say(@a, "a secret message")
    say(@a, "second")
    say(@b, "third")

    assert eventually(fn ->
             flush(c)
             Enum.sum_by(mine("chat_minute_users", "user_id"), & &1.messages) == 3
           end)

    [stream] = rows("streams", ["id"])
    assert Enum.all?(rows("chat_minutes", ["minute"]), &(&1.stream_id == stream.id))

    assert mine("chat_stream_users", "user_id") |> Enum.map(&{&1.user_id, &1.messages}) ==
             [{@a, 2}, {@b, 1}]

    assert Enum.all?(
             [@a, @b],
             &(Repo.query!("SELECT 1 FROM kick_users WHERE id = $1", [&1]).num_rows == 1)
           )

    %{rows: dump} =
      Repo.query!("SELECT * FROM chat_minutes, chat_minute_users, chat_stream_users, kick_users")

    refute inspect(dump) =~ "secret"
  end

  describe "chat logging (§12.8)" do
    test "off by default: no message text anywhere; on: messages and other events as sent",
         %{channel: c} do
      say(@a, "a secret message")
      assert eventually(fn -> flush(c) && mine("chat_minute_users", "user_id") != [] end)
      settle()
      assert rows("chat_messages", ["sent_at"]) == []
      refute inspect(Repo.query!("SELECT * FROM chat_minute_users, kick_users").rows) =~ "secret"

      # Turned on: the running processes hear it.
      {:ok, _} = KickTracker.ChatLog.configure(c, true, 90)
      pid = ChannelServer.whereis(c.kick_user_id)
      assert eventually(fn -> :sys.get_state(pid).channel.chat_log end)

      assert eventually(fn ->
               :sys.get_state(KickTracker.Tracking.whereis({:chat, c.id})).channel.chat_log
             end)

      say(@a, "first logged")
      say(@b, "second logged")

      topic = "chatrooms.#{c.chatroom_id}.v2"

      publish(topic, "App\\Events\\SomethingElse", ~s({"opaque":1}))

      assert eventually(fn ->
               flush(c)
               settle()

               rows("chat_messages", ["sent_at"])
               |> Enum.filter(&(&1.user_id in [@a, @b]))
               |> Enum.map(& &1.content)
               |> Enum.sort() == ["first logged", "second logged"]
             end)

      assert [%{channel_id: id, event: "App\\Events\\SomethingElse", payload: payload}] =
               rows("chat_log_events", ["id"])

      assert id == c.id
      assert payload == %{"data" => %{"opaque" => 1}}

      # Turned off: nothing more is kept.
      {:ok, _} = KickTracker.ChatLog.configure(c, false, 90)
      assert eventually(fn -> not :sys.get_state(pid).channel.chat_log end)
      say(@a, "not logged")

      assert eventually(fn ->
               flush(c) && Enum.sum_by(mine("chat_minute_users", "user_id"), & &1.messages) == 4
             end)

      settle()
      refute Enum.any?(rows("chat_messages", ["sent_at"]), &(&1.content == "not logged"))
    end

    test "a change made only in the database reaches the channel within a sync", %{channel: c} do
      Repo.query!("UPDATE channels SET chat_log = true WHERE id = $1", [c.id])
      KickTracker.Collector.Tracked.refresh()
      Manager.sync()
      pid = ChannelServer.whereis(c.kick_user_id)
      assert eventually(fn -> :sys.get_state(pid).channel.chat_log end)
    end
  end

  test "a host is stored with who and how many; other unknown events are not", %{channel: c} do
    topic = "chatrooms.#{c.chatroom_id}.v2"

    host = %{
      "chatroom_id" => c.chatroom_id,
      "host_username" => "SomeHost",
      "number_viewers" => 42,
      "optional_message" => "hello"
    }

    publish(topic, "App\\Events\\StreamHostEvent", Jason.encode!(host))
    publish(topic, "App\\Events\\SomethingElse", Jason.encode!(%{"x" => 1}))

    assert eventually(fn -> rows("channel_events", ["id"]) != [] end)
    settle()

    assert [%{channel_id: id, kind: "hosted_by", other_channel: "SomeHost", viewers: 42} = row] =
             rows("channel_events", ["id"])

    assert id == c.id

    assert row.payload == %{
             "event" => "App\\Events\\StreamHostEvent",
             "pusher_channel" => topic,
             "data" => Map.delete(host, "optional_message")
           }
  end

  test "a dropped connection is a recorded gap, then chat resumes", %{channel: c, socket: socket} do
    sim_ctl(:post, "/realtime/disconnect")
    assert eventually(fn -> not ChatSocket.subscribed?(socket) end)
    assert eventually(fn -> ChatSocket.subscribed?(socket) end)

    say(103)

    assert eventually(fn ->
             flush(c)
             rows("chat_minutes", ["minute"]) != []
           end)

    assert chat_coverage() == [true, false, true]
  end

  # "Listening" is written with the chat it vouches for, at a flush, so
  # after a "not listening" written at once: in time order.
  defp chat_coverage do
    rows("coverage", ["from_at", "id"])
    |> Enum.filter(&(&1.source == "chat"))
    |> Enum.map(& &1.ok)
  end

  test "a connection dropped soon after it came up doesn't start the backoff over",
       %{socket: socket} do
    # Before, every successful subscription reset the backoff to 1s, so a
    # server that accepted and then dropped was retried every second or two.
    for expected <- [2_000, 4_000] do
      sim_ctl(:post, "/realtime/disconnect")
      assert eventually(fn -> not ChatSocket.subscribed?(socket) end)
      assert eventually(fn -> ChatSocket.subscribed?(socket) end, 200)
      assert :sys.get_state(socket).backoff_ms == expected
    end

    for _ <- 1..50 do
      delay = ChatSocket.jitter(8_000)
      assert delay >= 6_000 and delay <= 8_000
    end
  end

  # KICK.md §6.1: a terminal close is never the end.
  for {how, push} <- [{"the socket's close code", false}, {"a disconnect push", true}] do
    test "a terminal close (#{how}) waits kicksdk's long wait and comes back as a new client; subscribing ends the streak",
         %{channel: c, socket: socket} do
      client_id = :sys.get_state(socket).client_id

      {state, log} =
        with_log(fn ->
          sim_ctl(:post, "/realtime/disconnect", %{
            "code" => 3501,
            "reason" => "banned",
            "push" => unquote(push)
          })

          assert eventually(fn -> not ChatSocket.subscribed?(socket) end)
          :sys.get_state(socket)
        end)

      assert log =~ "Kick won't take this client back"

      assert log =~
               if(unquote(push),
                 do: "Kick disconnected: 3501 banned",
                 else: ~s({:closed, 3501, "banned"})
               )

      # Five minutes, plus up to a quarter; the ordinary backoff is left as it was.
      assert state.terminal_backoff.terminal_closes == 1
      wait = Process.read_timer(state.timer)
      assert wait > 290_000 and wait <= 375_000
      assert state.backoff_ms == 1_000

      # The wait, cut short.
      Process.cancel_timer(state.timer)
      send(socket, :connect)
      assert eventually(fn -> ChatSocket.subscribed?(socket) end)

      state = :sys.get_state(socket)
      assert state.client_id not in [nil, client_id]
      assert state.terminal_backoff.terminal_closes == 0

      flush(c)
      assert chat_coverage() == [true, false, true]
    end
  end

  test "an ordinary drop leaves the terminal streak alone", %{socket: socket} do
    sim_ctl(:post, "/realtime/disconnect")
    assert eventually(fn -> not ChatSocket.subscribed?(socket) end)
    state = :sys.get_state(socket)
    assert state.terminal_backoff.terminal_closes == 0
    assert Process.read_timer(state.timer) <= 1_000
  end

  test "Kick asking to subscribe again is a recorded gap on the same connection", %{
    channel: c,
    socket: socket
  } do
    feed = "chatrooms.#{c.chatroom_id}.v2"
    client_id = :sys.get_state(socket).client_id
    unsub = %{"push" => %{"channel" => feed, "unsub" => %{"code" => 2500, "reason" => "again"}}}
    Sim.Realtime.Hub.broadcast(feed, [Jason.encode!(unsub)])

    assert eventually(fn ->
             flush(c)
             chat_coverage() == [true, false, true]
           end)

    assert ChatSocket.subscribed?(socket)
    assert :sys.get_state(socket).client_id == client_id
  end

  test "when the channel's process restarts, the socket restarts knowing the chatroom", %{
    channel: c,
    socket: socket
  } do
    # The channel's supervisor was started before the chatroom id was
    # known; before, the restarted socket got that first row (no chatroom)
    # and never connected again.
    Process.exit(ChannelServer.whereis(c.kick_user_id), :kill)

    new_socket =
      eventually(fn ->
        pid = KickTracker.Tracking.whereis({:chat, c.id})
        pid != socket and pid != nil and pid
      end)

    assert new_socket
    assert eventually(fn -> ChatSocket.subscribed?(new_socket) end, 200)
    assert :sys.get_state(new_socket).channel.chatroom_id == c.chatroom_id
  end

  test "a chatroom id that changes moves the socket to the new chatroom", %{
    channel: c,
    socket: socket
  } do
    Channels.announce(c.id, %{chatroom_id: c.chatroom_id + 1})

    assert eventually(fn -> :sys.get_state(socket).channel.chatroom_id == c.chatroom_id + 1 end)
    assert eventually(fn -> ChatSocket.subscribed?(socket) end, 200)

    flush(c)
    assert chat_coverage() == [true, false, true]
  end

  @tag :channel_id_unknown
  test "the channel's id, learnt from a follower poll, adds its feeds: a host leaving arrives there",
       %{
         channel: c,
         sim: sim,
         socket: socket
       } do
    feed = "channel.#{sim.channel_id}"
    run_source(KickTracker.Collector.Sources.Followers)
    assert eventually(fn -> Sim.Realtime.Hub.listened?(feed) end, 200)
    assert eventually(fn -> ChatSocket.subscribed?(socket) end, 200)
    assert :sys.get_state(socket).channel.kick_channel_id == sim.channel_id

    hosting = %{
      "slug" => "otherstreamer",
      "hosted" => %{"id" => 1, "slug" => "otherstreamer", "username" => "OtherStreamer"}
    }

    publish(feed, "App\\Events\\ChatMoveToSupportedChannelEvent", Jason.encode!(hosting))
    assert eventually(fn -> rows("channel_events", ["id"]) != [] end)
    settle()

    assert [%{channel_id: id, kind: "hosting", other_channel: "otherstreamer", payload: payload}] =
             rows("channel_events", ["id"])

    assert id == c.id
    assert payload["pusher_channel"] == feed
  end

  @tag sim: [realtime: [ttl_s: 2]]
  test "a token about to run out is refreshed, and the connection stays", %{
    channel: c,
    socket: socket
  } do
    session = :sys.get_state(socket).session
    Process.sleep(3_500)

    # The same connection: no reconnect, no gap.
    assert :sys.get_state(socket).session == session
    assert ChatSocket.subscribed?(socket)
    flush(c)
    assert chat_coverage() == [true]
  end
end
