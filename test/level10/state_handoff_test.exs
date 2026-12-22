defmodule Level10.StateHandoffTest do
  use ExUnit.Case

  alias Level10.ClusterReadiness
  alias Level10.Games
  alias Level10.Games.{GameRegistry, GameServer, GameSupervisor, Player, Settings}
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
