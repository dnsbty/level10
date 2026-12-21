defmodule Level10.StateHandoffTest do
  use ExUnit.Case

  alias Level10.Games
  alias Level10.Games.{GameRegistry, GameSupervisor, Player, Settings}
  alias Level10.StateHandoff

  @game_count 600

  test "a rolling shutdown preserves every game across more than one default sync batch" do
    cookie = :crypto.strong_rand_bytes(16) |> Base.encode16() |> String.to_charlist()
    {source, _} = start_node(cookie)
    {target, target_node} = start_node(cookie)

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

    wait_until(fn ->
      :peer.call(target, Horde.Registry, :count, [GameRegistry]) == @game_count and
        :peer.call(target, Horde.DynamicSupervisor, :count_children, [GameSupervisor]).active ==
          @game_count
    end)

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
  end

  @spec start_node(charlist()) :: {pid(), node()}
  defp start_node(cookie) do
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
