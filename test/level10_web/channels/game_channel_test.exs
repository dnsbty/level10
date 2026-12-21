defmodule Level10Web.GameChannelTest do
  use ExUnit.Case
  import Phoenix.ChannelTest
  alias Level10.Games
  alias Level10.Games.{Card, GameRegistry, GameServer, Player, Settings}
  alias Level10Web.GameChannel

  @endpoint Level10Web.Endpoint

  setup do
    assigns = %{join_code: "GONE", player_id: "alice", is_creator: true, skip_next_player: true}
    %{socket: %Phoenix.Socket{assigns: assigns}}
  end

  test "leaving a missing lobby closes the channel normally", %{socket: socket} do
    assert {:stop, :normal, ^socket} = GameChannel.handle_in("leave_lobby", %{}, socket)
  end

  test "a delayed update closes the channel when the game is gone", %{socket: socket} do
    assert {:stop, :normal, ^socket} = GameChannel.handle_info({:round_started, nil}, socket)
  end

  test "actions on a missing game return not_found", %{socket: socket} do
    card = %{"color" => "red", "value" => "one"}
    skip = %{"color" => "black", "value" => "skip"}

    for {event, params} <- [
          {"draw_card", %{"source" => "draw_pile"}},
          {"discard", %{"card" => card}},
          {"discard", %{"card" => skip}},
          {"table_cards", %{"table" => [[card]]}},
          {"add_to_table", %{"cards" => [card], "player_id" => "alice", "position" => 0}},
          {"start_game", %{}},
          {"mark_ready", %{}}
        ] do
      assert {:reply, {:error, :not_found}, ^socket} =
               GameChannel.handle_in(event, params, socket)
    end
  end

  describe "discard" do
    setup %{code: code} do
      host = %Player{id: Ecto.UUID.generate(), name: "Alice"}

      server =
        start_supervised!(%{
          id: GameServer,
          restart: :temporary,
          start:
            {GameServer, :start_link,
             [
               {code, host, Settings.default()},
               [name: {:via, Horde.Registry, {GameRegistry, code}}]
             ]}
        })

      %{server: server, host: host}
    end

    @tag code: "WAIT"
    test "an early skip cannot block the lobby", %{code: code, host: host} do
      socket = socket(Level10Web.UserSocket, "player", %{player_id: host.id})
      {:ok, _, channel} = subscribe_and_join(socket, GameChannel, "game:" <> code)
      assert_push "players_updated", _, 1000
      ref = push(channel, "discard", %{"card" => %{"color" => "black", "value" => "skip"}})
      assert_reply ref, :error, :invalid_stage, 1000
      assert Games.get(code).current_stage == :lobby
      :ok = Games.delete_game(code)
    end

    @tag capture_log: true, code: "SLOW"
    test "a late discard refreshes the player's hand without replaying the move", %{
      server: server,
      code: code
    } do
      :ok = Games.join_game(code, %Player{id: Ecto.UUID.generate(), name: "Bob"})
      :ok = Games.start_game(code)
      card = Card.new(:one, :blue)

      game =
        :sys.replace_state(server, fn game ->
          hand = [card | game.hands[game.current_player.id]]

          %{
            game
            | current_turn_drawn?: true,
              hands: Map.put(game.hands, game.current_player.id, hand)
          }
        end)

      id = game.current_player.id
      [^card | remaining] = game.hands[id]
      socket = socket(Level10Web.UserSocket, "player", %{player_id: id})
      {:ok, _, channel} = subscribe_and_join(socket, GameChannel, "game:" <> code)
      assert_push "latest_state", %{has_drawn: true}, 1000

      :ok = :sys.suspend(server)

      try do
        ref = push(channel, "discard", %{"card" => %{"color" => "blue", "value" => "one"}})
        assert_reply ref, :error, :timeout, 6500
        assert {:messages, messages} = Process.info(server, :messages)

        assert [{:"$gen_call", _, {:discard, {^id, ^card}}}] =
                 Enum.filter(messages, &match?({:"$gen_call", _, {:discard, _}}, &1))
      after
        :sys.resume(server)
      end

      assert_push "latest_state", %{hand: ^remaining, has_drawn: false, discard_top: ^card}, 1000
      assert Games.get(code).current_turn == game.current_turn + 1
      :ok = Games.delete_game(code)
    end
  end
end
