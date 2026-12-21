defmodule Level10Web.GameLiveTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Level10.Games
  alias Level10.Games.{Card, Game, GameRegistry, GameServer, Player, Settings}

  @endpoint Level10Web.Endpoint

  setup %{code: code} do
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
    %{server: server}
  end

  @tag code: "WINS"
  test "the winner can reload after playing their last card onto the table", %{
    server: server,
    code: code
  } do
    last_card = Card.new(:one, :yellow)

    game =
      :sys.replace_state(server, fn game ->
        id = game.current_player.id

        groups = %{
          0 => Enum.map([:red, :blue, :green], &Card.new(:one, &1)),
          1 => Enum.map([:red, :blue, :green], &Card.new(:two, &1))
        }

        %{
          game
          | current_turn_drawn?: true,
            hands: Map.put(game.hands, id, [last_card]),
            table: %{id => groups}
        }
      end)

    player = game.current_player
    :ok = Games.add_to_table(code, player.id, player.id, 0, [last_card])

    conn = Plug.Test.init_test_session(build_conn(), user_id: player.id, user_name: player.name)
    {:ok, view, html} = live(conn, "/game/#{code}")

    assert html =~ "You won the current round."
    assert has_element?(view, "[role=dialog]", "You won the current round.")
    refute has_element?(view, "[phx-value-position=new]")
  end

  @tag code: "SKIP"
  test "choosing a skip target leaves the next player free to play", %{server: server, code: code} do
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
