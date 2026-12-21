defmodule Level10.StateHandoffTest do
  use ExUnit.Case

  alias Level10.ClusterReadiness
  alias Level10.Games
  alias Level10.Games.{GameRegistry, Player, Settings}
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

  @spec health_status(pid()) :: integer()
  defp health_status(peer) do
    conn = :peer.call(peer, Plug.Test, :conn, [:get, "/health"])
    :peer.call(peer, Level10Web.Endpoint, :call, [conn, []]).status
  end

  @spec start_node(charlist(), [node()]) :: {pid(), node()}
  defp start_node(cookie, peers \\ []) do
    paths =
      for path <- :code.get_path(),
          File.dir?(path),
          do: Path.absname(to_string(path)) |> String.to_charlist()

    options = %{
      name: :peer.random_name(),
      host: ~c"127.0.0.1",
      longnames: true,
      connection: :standard_io,
      args: [~c"-setcookie", cookie, ~c"+S", ~c"2", ~c"-pa" | paths]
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
