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

  @tag code: "LATE"
  test "a delayed click cannot select a drawn card already on the table", %{
    server: server,
    code: code
  } do
    hand = for value <- [:one, :two], color <- [:red, :blue, :green], do: Card.new(value, color)

    game =
      :sys.replace_state(server, fn game ->
        hands = Map.put(game.hands, game.current_player.id, hand ++ [Card.new(:three, :yellow)])
        %{game | current_turn_drawn?: true, hands: hands}
      end)

    player = game.current_player
    conn = Plug.Test.init_test_session(build_conn(), user_id: player.id, user_name: player.name)
    {:ok, view, _} = live(conn, "/game/#{code}")

    for position <- ~w(new 0 1), do: render_click(view, "toggle_selected", %{position: position})
    render_click(view, "table_cards", %{position: "0"})
    refute has_element?(view, "[phx-value-position=new]")

    # Replay a click sent before the drawn card disappeared.
    render_click(view, "toggle_selected", %{position: "new"})
    render_click(view, "toggle_selected", %{position: "0"})
    render_click(view, "toggle_selected", %{position: "1"})
    render_click(view, "table_cards", %{position: "1"})
    assert has_element?(view, "[phx-click=table_cards][phx-value-position='1']")
    assert Games.get_table(code)[player.id] == nil

    render_click(view, "toggle_selected", %{position: "2"})
    render_click(view, "table_cards", %{position: "1"})
    assert %{0 => [_, _, _], 1 => [_, _, _]} = Games.get_table(code)[player.id]
  end

  @tag code: "FLYT"
  test "confirmed moves animate once for each player without disclosing a stock face", %{
    server: server,
    code: code
  } do
    card = Card.new(:seven, :red)

    game =
      :sys.replace_state(server, fn game ->
        %{game | draw_pile: [card | game.draw_pile], discard_pile: [card | game.discard_pile]}
      end)

    player = game.current_player
    opponent = Game.next_player(game, player.id)
    conn = Plug.Test.init_test_session(build_conn(), user_id: player.id, user_name: player.name)
    {:ok, local, _} = live(conn, "/game/#{code}")

    conn =
      Plug.Test.init_test_session(build_conn(), user_id: opponent.id, user_name: opponent.name)

    {:ok, remote, _} = live(conn, "/game/#{code}")
    player_id = player.id

    local |> element("[phx-value-source=draw_pile]") |> render_click()
    assert_push_event(local, "card-motion:before", %{action: :draw, source: :draw_pile})
    assert_push_event(local, "card-motion:after", %{})

    assert_push_event(remote, "card-motion:before", remote_draw)
    assert remote_draw == %{action: :draw, source: :draw_pile, player_id: player_id}

    assert_push_event(remote, "card-motion:after", %{})

    local |> element("[phx-value-source=draw_pile]") |> render_click()
    refute_push_event(local, "card-motion:before", %{})

    local |> element("[phx-value-position=new]") |> render_click()
    local |> element("[phx-value-source=discard_pile]") |> render_click()
    assert_push_event(local, "card-motion:before", %{action: :discard, position: "new"})

    assert_push_event(remote, "card-motion:before", %{
      action: :discard,
      player_id: ^player_id
    })

    assert_push_event(remote, "card-motion:after", %{})
  end

  @tag code: "HITS"
  test "table additions animate for both players only after acceptance", %{
    server: server,
    code: code
  } do
    seven = Card.new(:seven, :red)
    eights = Enum.map([:red, :blue, :green], &Card.new(:eight, &1))
    sevens = [seven, Card.new(:seven, :blue), Card.new(:seven, :green)]
    other = Card.new(:nine, :yellow)

    game =
      :sys.replace_state(server, fn game ->
        player = game.current_player
        opponent = Game.next_player(game, player.id)
        groups = %{0 => sevens, 1 => eights}

        %{
          game
          | current_turn_drawn?: true,
            hands: Map.put(game.hands, player.id, [seven, other]),
            table: %{player.id => groups, opponent.id => groups}
        }
      end)

    player = game.current_player
    opponent = Game.next_player(game, player.id)

    [local, remote] =
      for viewer <- [player, opponent] do
        conn =
          Plug.Test.init_test_session(build_conn(), user_id: viewer.id, user_name: viewer.name)

        {:ok, view, _} = live(conn, "/game/#{code}")
        view
      end

    player_id = player.id
    table_id = opponent.id
    target = "[data-card-group][phx-value-player_id='#{table_id}'][phx-value-position='0']"

    local |> element("[data-card-slot='0']") |> render_click()
    local |> element(target) |> render_click()

    refute_push_event(local, "card-motion:before", %{})
    refute_push_event(remote, "card-motion:before", %{})

    local |> element("[data-card-slot='0']") |> render_click()
    local |> element("[data-card-slot='new']") |> render_click()
    local |> element(target) |> render_click()

    assert_push_event(local, "card-motion:before", %{
      action: :table,
      table_id: ^table_id,
      group_position: 0,
      positions: ["new"]
    })

    assert_push_event(remote, "card-motion:before", remote_move)

    assert remote_move == %{
             action: :table,
             player_id: player_id,
             table_id: table_id,
             group_position: 0
           }

    assert_push_event(local, "card-motion:after", %{})
    assert_push_event(remote, "card-motion:after", %{})
    refute has_element?(local, "[data-card-slot='new']")
    assert has_element?(remote, target <> " > div:nth-child(4) svg")

    assert Enum.frequencies(Games.get_table(code)[table_id][0]) ==
             Enum.frequencies([seven | sevens])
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

    assert_push_event(view, "card-motion:before", %{action: :draw, source: :draw_pile})
    assert_push_event(view, "card-motion:before", %{action: :discard, position: "new"})
    refute has_element?(view, "#select-skip-modal-headline")
    assert Games.get_skipped_players(code) == MapSet.new([target.id])
    assert Games.get_current_turn(code) == next
  end
end
