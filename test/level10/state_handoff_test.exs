defmodule Level10.StateHandoffTest do
  use ExUnit.Case

  alias Level10.ClusterReadiness
  alias Level10.Games
  alias Level10.Games.{GameRegistry, GameServer, GameSupervisor, Player, Settings}
  alias Level10.HandoffPeers
  alias Level10.StateHandoff

  @game_count 600

  test "a blue-green shutdown preserves every game across more than one default sync batch" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, source_node} = start_node(cookie)
    {target, target_node} = start_node(cookie, [source_node])

    assert health_status(target) == 503
    expected = Enum.map([source_node, target_node], &Atom.to_string/1)
    refute :peer.call(target, ClusterReadiness, :joined?, [[]])
    refute :peer.call(target, ClusterReadiness, :joined?, [expected])
    assert :peer.call(target, ClusterReadiness, :joined?, [[Atom.to_string(target_node)]])

    # Start all games on one machine, as happens when the other machine is replaced.
    games =
      for _ <- 1..@game_count, into: %{} do
        {:ok, code} =
          :peer.call(source, Games, :create_game, [
            %Player{id: "a", name: "Alice"},
            Settings.default()
          ])

        :ok = :peer.call(source, Games, :join_game, [code, %Player{id: "b", name: "Bob"}])
        :ok = :peer.call(source, Games, :start_game, [code])
        {code, :peer.call(source, Games, :get, [code])}
      end

    assert map_size(games) == @game_count
    assert :peer.call(source, Node, :connect, [target_node])

    wait_until(fn -> :peer.call(target, ClusterReadiness, :ready?, []) end)
    assert health_status(target) == 200
    refute :peer.call(target, ClusterReadiness, :joined?, [["missing@host" | expected]])

    # Delay replication past the old fixed 500 ms wait while Horde remains responsive.
    :ok = :peer.call(target, :sys, :suspend, [StateHandoff.Crdt])
    :ok = :peer.call(source, :init, :stop, [])
    wait_until(fn -> :peer.call(source, StateHandoff, :size, []) > 0 end)
    Process.sleep(750)
    :ok = :peer.call(target, :sys, :resume, [StateHandoff.Crdt])

    wait_until(fn ->
      :peer.call(target, Node, :list, []) == [] and
        :peer.call(target, Horde.Registry, :count, [GameRegistry]) == @game_count
    end)

    # Horde can restart every process with the right code but a fresh, empty lobby.
    for {code, game} <- games do
      assert :peer.call(target, Games, :get, [code]) == game
    end

    assert :peer.call(target, StateHandoff, :size, []) == 0
    assert health_status(target) == 200
  end

  test "shutdown without a surviving peer warns once and keeps the local saves" do
    # Simulate shutdown only in StateHandoff so the test node stays eligible for placement.
    :sys.replace_state(StateHandoff, &%{&1 | terminating: true})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        tasks =
          for code <- ~w(ONE1 TWO2) do
            Task.async(fn -> StateHandoff.handoff(code, %Games.Game{join_code: code}) end)
          end

        assert [{:error, :unconfirmed}, {:error, :unconfirmed}] = Task.await_many(tasks)
      end)

    assert length(Regex.scan(~r/no non-retiring peers connected/, log)) == 1
    assert length(Regex.scan(~r/Shutdown handoff failed/, log)) == 1
    assert %{"ONE1" => _, "TWO2" => _} = StateHandoff.get()
  after
    :sys.replace_state(
      StateHandoff,
      &%{&1 | terminating: false, warned_no_peers: false, reported_failure: false}
    )

    for code <- ~w(ONE1 TWO2), do: StateHandoff.pickup(code)
  end

  test "shutdown waits for a late survivor and verifies its copy" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, old} = start_node(cookie)
    {target, _} = start_node(cookie)
    :ok = :peer.call(source, StateHandoff, :prepare_for_shutdown, [])
    game = %Games.Game{join_code: "LATE"}
    task = Task.async(fn -> :peer.call(source, StateHandoff, :handoff, ["LATE", game]) end)
    wait_until(fn -> :peer.call(source, StateHandoff, :size, []) == 1 end)
    refute Task.yield(task, 200)
    assert :peer.call(target, Node, :connect, [old])
    assert :ok = Task.await(task)
    assert %{"LATE" => {^game, _}} = :peer.call(target, StateHandoff, :get, [])
    assert :peer.call(target, HandoffPeers, :retiring?, [old])
  end

  test "shutdown reconnects a lost survivor without automatic distribution connections" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    flags = ~w(-kernel dist_auto_connect once)c
    {source, old} = start_node(cookie, [], flags)
    {target, survivor} = start_node(cookie, [], flags)
    assert :peer.call(source, Node, :connect, [survivor])
    :ok = :peer.call(source, StateHandoff, :prepare_for_shutdown, [])
    wait_until(fn -> :peer.call(target, HandoffPeers, :retiring?, [old]) end)
    assert :peer.call(target, Node, :disconnect, [old])
    wait_until(fn -> :peer.call(target, Node, :list, []) == [old] end)
    wait_until(fn -> :peer.call(target, HandoffPeers, :retiring?, [old]) end)
    game = %Games.Game{join_code: "BACK"}
    assert :ok = :peer.call(source, StateHandoff, :handoff, ["BACK", game])
    assert %{"BACK" => {^game, _}} = :peer.call(target, StateHandoff, :get, [])
  end

  test "losing the source DNS record during shutdown keeps the handoff connected" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    flags = ~w(-kernel dist_auto_connect once)c
    {source, old} = start_node(cookie, [], flags)
    {target, survivor} = start_node(cookie, [], flags)
    player = %Player{id: "a", name: "Alice"}
    {:ok, code} = :peer.call(source, Games, :create_game, [player, Settings.default()])
    :ok = :peer.call(source, Games, :join_game, [code, %Player{id: "b", name: "Bob"}])
    game = :peer.call(source, Games, :get, [code])

    assert :peer.call(target, Node, :connect, [old])
    expected = Enum.map([old, survivor], &Atom.to_string/1)
    wait_until(fn -> :peer.call(target, ClusterReadiness, :joined?, [expected]) end)

    :ok = :peer.call(source, :init, :stop, [])
    wait_until(fn -> :peer.call(target, HandoffPeers, :retiring?, [old]) end)
    :ok = :peer.call(target, Level10.FlyDNS, :poll_without, [old])
    assert [^old] = :peer.call(target, Node, :list, [])

    wait_until(fn -> :peer.call(target, Node, :list, []) == [] end)
    wait_until(fn -> :peer.call(target, Games, :get, [code]) == game end)
    assert :peer.call(target, StateHandoff, :size, []) == 0
  end

  test "a game moves directly to the survivor when another machine is retiring" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, old} = start_node(cookie)
    {retiring, leaving} = start_node(cookie)
    {target, survivor} = start_node(cookie)

    # Choose a game that unmodified Horde would send to the second outgoing node.
    spec = spec_for_node(leaving, survivor)
    code = spec.id
    {:ok, _} = :peer.call(source, Horde.DynamicSupervisor, :start_child, [GameSupervisor, spec])
    :ok = :peer.call(source, Games, :join_game, [code, %Player{id: "b", name: "Bob"}])
    game = :peer.call(source, Games, :get, [code])

    for remote <- [leaving, survivor], do: assert(:peer.call(source, Node, :connect, [remote]))
    expected = Enum.map([old, leaving, survivor], &Atom.to_string/1)
    wait_until(fn -> :peer.call(target, ClusterReadiness, :joined?, [expected]) end)

    # Stagger the notices, leaving Horde running on the second outgoing
    # machine so it would still be eligible without the placement filter.
    :ok = :peer.call(source, :init, :stop, [])
    wait_until(fn -> :peer.call(target, HandoffPeers, :retiring?, [old]) end)
    :ok = :peer.call(retiring, StateHandoff, :prepare_for_shutdown, [])
    wait_until(fn -> :peer.call(target, HandoffPeers, :retiring?, [leaving]) end)
    assert [{pid, _}] = :peer.call(target, Horde.Registry, :lookup, [GameRegistry, code])
    assert node(pid) == old

    wait_until(fn -> :peer.call(target, Node, :list, []) == [leaving] end)

    wait_until(fn ->
      case :peer.call(target, Horde.Registry, :lookup, [GameRegistry, code]) do
        [{pid, _}] -> node(pid) == survivor
        [] -> false
      end
    end)

    assert :peer.call(target, Games, :get, [code]) == game
    assert :peer.call(target, StateHandoff, :size, []) == 0
  end

  test "game creation returns an error when the only machine is retiring" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {peer, local} = start_node(cookie)
    :ok = :peer.call(peer, StateHandoff, :prepare_for_shutdown, [])
    wait_until(fn -> :peer.call(peer, HandoffPeers, :retiring?, [local]) end)
    player = %Player{id: "a", name: "Alice"}
    assert :error = :peer.call(peer, Games, :create_game, [player, Settings.default()])
    assert :peer.call(peer, Horde.Registry, :count, [GameRegistry]) == 0
  end

  test "handoff skips a retiring peer but waits for the surviving replica" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, old} = start_node(cookie)
    {retiring, leaving} = start_node(cookie)
    {target, survivor} = start_node(cookie)
    for remote <- [leaving, survivor], do: assert(:peer.call(source, Node, :connect, [remote]))
    expected = Enum.map([old, leaving, survivor], &Atom.to_string/1)
    wait_until(fn -> :peer.call(source, ClusterReadiness, :joined?, [expected]) end)

    :ok = :peer.call(retiring, StateHandoff, :prepare_for_shutdown, [])
    wait_until(fn -> :peer.call(source, HandoffPeers, :retiring?, [leaving]) end)
    refute :peer.call(source, HandoffPeers, :retiring?, [survivor])

    for peer <- [retiring, target], do: :peer.call(peer, :sys, :suspend, [StateHandoff.Crdt])
    game = %Level10.Games.Game{join_code: "MOVE"}
    task = Task.async(fn -> :peer.call(source, StateHandoff, :handoff, ["MOVE", game]) end)
    wait_until(fn -> :peer.call(source, StateHandoff, :size, []) == 1 end)
    refute Task.yield(task, 200)
    :ok = :peer.call(target, :sys, :resume, [StateHandoff.Crdt])
    assert :ok = Task.await(task, 1_500)
    assert %{"MOVE" => {^game, _}} = :peer.call(target, StateHandoff, :get, [])
    :ok = :peer.call(retiring, :sys, :resume, [StateHandoff.Crdt])
    wait_until(fn -> :peer.call(retiring, StateHandoff, :size, []) == 1 end)
  end

  test "a restart waits for a late snapshot instead of returning a new lobby" do
    {target, spec, game} = prepare_restart()
    {:ok, pid} = :peer.call(target, Supervisor, :start_child, [Level10.Supervisor, spec])
    assert :timeout = :peer.call(target, Games, :get, [game.join_code, 100])

    deliver_snapshot(target, game)
    assert :peer.call(target, GenServer, :call, [pid, :get]) == game
  end

  test "a restart can still use a replica after another node removes the shared save" do
    {target, spec, game} = prepare_restart()
    deliver_snapshot(target, game)
    :peer.call(target, DeltaCrdt, :delete, [StateHandoff.Crdt, game.join_code])
    assert :peer.call(target, StateHandoff, :size, []) == 0

    {:ok, pid} = :peer.call(target, Supervisor, :start_child, [Level10.Supervisor, spec])
    assert :peer.call(target, GenServer, :call, [pid, :get]) == game
  end

  test "a restart with no snapshot stops without publishing a fresh lobby" do
    {target, spec, game} = prepare_restart()
    {:ok, pid} = :peer.call(target, Supervisor, :start_child, [Level10.Supervisor, spec])
    wait_until(fn -> not :peer.call(target, Process, :alive?, [pid]) end)
    assert :peer.call(target, Games, :get, [game.join_code]) == :not_found
    assert :peer.call(target, StateHandoff, :size, []) == 0
  end

  test "survivors recover a missed restart without replacing a live game" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, old} = start_node(cookie)
    {first, a} = start_node(cookie)
    {second, b} = start_node(cookie)
    survivors = [first, second]

    player = %Player{id: "a", name: "Alice"}
    code = "SAVE"
    arg = {code, player, Settings.default()}

    spec = %{
      id: code,
      start: {Level10.FailedHandoff, :start_link, [old, arg]},
      restart: :temporary
    }

    {:ok, _} = :peer.call(source, Horde.DynamicSupervisor, :start_child, [GameSupervisor, spec])
    :ok = :peer.call(source, Games, :join_game, [code, %Player{id: "b", name: "Bob"}])
    :ok = :peer.call(source, Games, :start_game, [code])
    game = :peer.call(source, Games, :get, [code])

    {:ok, live} = :peer.call(first, Games, :create_game, [player, Settings.default()])
    [{pid, _}] = :peer.call(first, Horde.Registry, :lookup, [GameRegistry, live])
    for remote <- [a, b], do: assert(:peer.call(source, Node, :connect, [remote]))
    expected = Enum.map([old, a, b], &Atom.to_string/1)
    wait_until(fn -> :peer.call(first, ClusterReadiness, :joined?, [expected]) end)

    # A snapshot alone must not cause a duplicate start.
    current = :peer.call(first, Games, :get, [live])
    :ok = :peer.call(first, StateHandoff, :handoff, [live, current])
    :ok = :peer.call(source, :init, :stop, [])
    wait_until(fn -> :peer.call(first, Node, :list, []) == [b] end)

    for peer <- survivors do
      assert :peer.call(peer, StateHandoff, :size, []) == 2

      :ok =
        :peer.call(peer, Application, :put_env, [
          :level10,
          :cluster_discovery,
          {Enum, :to_list, [Enum.map([a, b], &Atom.to_string/1)]}
        ])
    end

    for peer <- survivors do
      wait_until(fn -> :peer.call(peer, StateHandoff, :size, []) == 1 end)
      wait_until(fn -> :peer.call(peer, Games, :get, [code]) == game end)
      assert [{^pid, _}] = :peer.call(peer, Horde.Registry, :lookup, [GameRegistry, live])

      assert :peer.call(peer, Horde.DynamicSupervisor, :count_children, [GameSupervisor]).active ==
               2
    end

    assert {:error, _} = :peer.call(first, Games, :recover_game, ["NONE"])
    assert :peer.call(first, Games, :get, ["NONE"]) == :not_found
  end

  test "joining through a peer keeps registrations learned before a direct connection" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    # Control the order of connections instead of allowing Erlang to fill in the mesh.
    flags =
      ~w(-connect_all false -kernel dist_auto_connect never prevent_overlapping_partitions false)c

    {owner, owner_node} = start_node(cookie, [], flags)
    {bridge, bridge_node} = start_node(cookie, [], flags)
    {replacement, replacement_node} = start_node(cookie, [], flags)
    {other, other_node} = start_node(cookie, [], flags)

    # Keep the game on its original node while we deliberately block direct
    # connections. Horde's supervisor would treat an unreachable owner as dead.
    code = "JOIN"
    player = %Player{id: "a", name: "Alice"}
    name = {:via, Horde.Registry, {GameRegistry, code}}

    spec = %{
      id: code,
      start: {GameServer, :start_link, [{code, player, Settings.default()}, [name: name]]},
      restart: :temporary
    }

    {:ok, pid} = :peer.call(owner, Supervisor, :start_child, [Level10.Supervisor, spec])
    assert :peer.call(bridge, Node, :connect, [owner_node])

    wait_until(fn ->
      :peer.call(bridge, Horde.Registry, :lookup, [GameRegistry, code]) == [{pid, nil}]
    end)

    # Delay the direct connection while the bridge shares the owner's registrations.
    assert :peer.call(replacement, Node, :connect, [bridge_node])

    wait_until(fn ->
      :peer.call(replacement, Horde.Registry, :count, [GameRegistry]) == 1
    end)

    refute owner_node in :peer.call(replacement, Node, :list, [])
    assert :peer.call(other, Node, :connect, [replacement_node])

    wait_until(fn ->
      {GameRegistry, other_node} in :peer.call(replacement, Horde.Cluster, :members, [
        GameRegistry
      ])
    end)

    wait_until(fn -> :peer.call(other, Horde.Registry, :count, [GameRegistry]) == 1 end)
    assert :peer.call(owner, Process, :alive?, [pid])

    # Finish the mesh and confirm each peer resolves the original process.
    for {peer, remote} <- [{replacement, owner_node}, {other, owner_node}, {other, bridge_node}] do
      assert :peer.call(peer, Node, :connect, [remote])
    end

    for peer <- [replacement, bridge, owner, other] do
      wait_until(fn ->
        :peer.call(peer, Horde.Registry, :lookup, [GameRegistry, code]) == [{pid, nil}]
      end)
    end

    :ok = :peer.stop(other)

    for peer <- [replacement, bridge, owner] do
      wait_until(fn ->
        {GameRegistry, other_node} not in :peer.call(peer, Horde.Cluster, :members, [GameRegistry])
      end)

      assert :peer.call(peer, Horde.Registry, :lookup, [GameRegistry, code]) == [{pid, nil}]
    end
  end

  @spec spec_for_node(node(), node()) :: Supervisor.child_spec()
  defp spec_for_node(leaving, survivor) do
    members =
      for peer <- [leaving, survivor],
          do: %Horde.DynamicSupervisor.Member{name: {GameSupervisor, peer}, status: :alive}

    player = %Player{id: "a", name: "Alice"}

    Enum.find_value(1000..9999, fn number ->
      code = Integer.to_string(number)
      name = {:via, Horde.Registry, {GameRegistry, code}}

      spec = %{
        id: code,
        start: {GameServer, :start_link, [{code, player, Settings.default()}, [name: name]]},
        restart: :temporary
      }

      {:ok, %{name: {_, chosen}}} = Horde.UniformDistribution.choose_node(spec, members)
      if chosen == leaving, do: spec
    end)
  end

  @spec prepare_restart() :: {pid(), Supervisor.child_spec(), Level10.Games.Game.t()}
  defp prepare_restart do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, old} = start_node(cookie)
    {target, _} = start_node(cookie)
    player = %Player{id: "a", name: "Alice"}
    settings = Settings.default()
    {:ok, code} = :peer.call(source, Games, :create_game, [player, settings])
    :ok = :peer.call(source, Games, :join_game, [code, %Player{id: "b", name: "Bob"}])
    :ok = :peer.call(source, Games, :start_game, [code])
    game = :peer.call(source, Games, :get, [code])
    assert :peer.call(target, Node, :connect, [old])
    wait_until(fn -> :peer.call(target, Games, :get, [code]) == game end)

    # Deliver the restart before the save, using the same child spec as the source.
    :ok = :peer.call(source, Games, :delete_game, [code])
    wait_until(fn -> :peer.call(target, Horde.Registry, :count, [GameRegistry]) == 0 end)
    name = {:via, Horde.Registry, {GameRegistry, code}}

    spec = %{
      id: code,
      start: {GameServer, :start_link, [{code, player, settings}, [name: name]]},
      restart: :temporary
    }

    {target, spec, game}
  end

  @spec deliver_snapshot(pid(), Level10.Games.Game.t()) :: :ok
  defp deliver_snapshot(peer, game) do
    :peer.call(peer, DeltaCrdt, :put, [
      StateHandoff.Crdt,
      game.join_code,
      {game, NaiveDateTime.utc_now()}
    ])

    :ok
  end

  @spec health_status(pid()) :: integer()
  defp health_status(peer) do
    conn = :peer.call(peer, Plug.Test, :conn, [:get, "/health"])
    :peer.call(peer, Level10Web.Endpoint, :call, [conn, []]).status
  end

  @spec start_node(charlist(), [node()], [charlist()]) :: {pid(), node()}
  defp start_node(cookie, peers \\ [], flags \\ []) do
    paths =
      for path <- :code.get_path(),
          File.dir?(path),
          do: Path.absname(to_string(path)) |> String.to_charlist()

    options = %{
      name: :peer.random_name(),
      host: ~c"127.0.0.1",
      longnames: true,
      connection: :standard_io,
      args:
        flags ++
          [
            ~c"-setcookie",
            cookie,
            ~c"+S",
            ~c"2",
            ~c"-pa" | paths
          ]
    }

    {:ok, peer, name} =
      start_supervised(%{
        id: options.name,
        start: {:peer, :start_link, [options]},
        restart: :temporary
      })

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:elixir])

    :ok =
      :peer.call(peer, Application, :put_all_env, [
        [level10: Application.get_all_env(:level10), logger: [level: :error]]
      ])

    expected = Enum.map([name | peers], &Atom.to_string/1)

    :ok =
      :peer.call(peer, Application, :put_env, [
        :level10,
        :cluster_discovery,
        {Enum, :to_list, [expected]}
      ])

    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:level10], 15_000)
    {peer, name}
  end

  @spec wait_until((-> boolean()), non_neg_integer()) :: :ok
  defp wait_until(condition, tries \\ 200)
  defp wait_until(_, 0), do: flunk("cluster did not converge")

  defp wait_until(condition, tries) do
    if condition.() do
      :ok
    else
      Process.sleep(50)
      wait_until(condition, tries - 1)
    end
  end
end
