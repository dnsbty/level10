defmodule Level10Web.GameChannelTest do
  use ExUnit.Case
  alias Level10Web.GameChannel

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
end
