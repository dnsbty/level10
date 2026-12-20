defmodule Level10Web.GameLiveTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Level10.Games
  alias Level10.Games.{Card, Game, GameRegistry, GameServer, Player, Settings}

  @endpoint Level10Web.Endpoint

  test "choosing a skip target leaves the next player free to play" do
    code = "SKIP"

    [host, second, third] =
      for name <- ~w(Alice Bob Carol), do: %Player{id: Ecto.UUID.generate(), name: name}

    server =
      start_supervised!(%{
        id: GameServer,
        start:
          {GameServer, :start_link,
           [
             {code, host, Settings.default()},
             [name: {:via, Horde.Registry, {GameRegistry, code}}]
           ]}
      })

    :ok = Games.join_game(code, second)
    :ok = Games.join_game(code, third)
    :ok = Games.start_game(code)

    game =
      :sys.replace_state(server, fn game ->
        %{game | draw_pile: [Card.new(:skip) | game.draw_pile]}
      end)

    player = game.current_player
    next = Game.next_player(game, player.id)
    target = Game.next_player(game, next.id)

    conn = Plug.Test.init_test_session(build_conn(), user_id: player.id, user_name: player.name)
    {:ok, view, _} = live(conn, "/game/#{code}")
    view |> element("[phx-value-source=draw_pile]") |> render_click()
    view |> element("[phx-value-position=new]") |> render_click()
    view |> element("[phx-value-source=discard_pile]") |> render_click()
    view |> element("[role=dialog] button", target.name) |> render_click()

    refute has_element?(view, "#select-skip-modal-headline")
    assert Games.get_skipped_players(code) == MapSet.new([target.id])
    assert Games.get_current_turn(code) == next
  end
end
