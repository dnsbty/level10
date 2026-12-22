defmodule Level10.Games.GameServerTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Level10.Games
  alias Level10.Games.{GameRegistry, GameServer, Player, Settings}
  alias Level10.StateHandoff

  @moduletag :capture_log

  setup do
    Logger.put_module_level(GameServer, :info)
    on_exit(fn -> Logger.delete_module_level(GameServer) end)

    code = "LOGS"
    player = %Player{id: "private-id", name: "Private name"}
    name = {:via, Horde.Registry, {GameRegistry, code}}

    pid =
      start_supervised!(%{
        id: GameServer,
        restart: :temporary,
        start: {GameServer, :start_link, [{code, player, Settings.default()}, [name: name]]}
      })

    %{pid: pid, code: code, player: player}
  end

  test "the final ready action identifies a game ending without a handoff", %{
    pid: pid,
    code: code,
    player: player
  } do
    :sys.replace_state(
      pid,
      &%{&1 | current_stage: :finish, remaining_players: MapSet.new([player.id])}
    )

    ref = Process.monitor(pid)

    log =
      capture_log(fn ->
        assert :ok = Games.mark_player_ready(code, player.id)
        assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
      end)

    assert log =~ "Stopped game LOGS without handoff stage=finish reason=game_over"
    refute log =~ player.id
    refute log =~ player.name
    refute Map.has_key?(StateHandoff.get(), code)
  end

  test "inactive cleanup of a finished game is distinct from the final ready action", %{pid: pid} do
    :sys.replace_state(pid, &%{&1 | current_stage: :finish, updated_at: nil})

    log =
      capture_log(fn ->
        refute GenServer.call(pid, :active?)
        :ok = Games.delete_game(pid)
      end)

    assert log =~ "Game LOGS eligible for inactive cleanup stage=finish"
    assert log =~ "Stopped game LOGS without handoff stage=finish reason=normal"
    refute log =~ "reason=game_over"
  end

  test "shutdown logs the stage and still hands off the game", %{pid: pid, code: code} do
    game = :sys.replace_state(pid, &%{&1 | current_stage: :play})
    log = capture_log(fn -> :ok = Games.delete_game(pid, :shutdown) end)

    assert StateHandoff.pickup(code) == game
    assert log =~ "Terminating game LOGS for handoff stage=play reason=:shutdown"
    refute log =~ "without handoff"
  end

  test "leaving an empty lobby records the deletion request and normal exit", %{
    code: code,
    player: player
  } do
    log = capture_log(fn -> assert :ok = Games.delete_player(code, player.id) end)
    assert log =~ "Last player left game LOGS"
    assert log =~ "Stopped game LOGS without handoff stage=lobby reason=normal"
  end
end
