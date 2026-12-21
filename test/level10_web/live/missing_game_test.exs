defmodule Level10Web.MissingGameTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Level10.Games
  alias Level10.Games.{GameRegistry, GameServer, Player, Settings}

  @endpoint Level10Web.Endpoint

  for path <- ~w(/scores/F5IK /game/F5IK /display/F5IK /wait/F5IK) do
    test "redirects home with an explanation for #{path}" do
      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "This game is no longer available."}}}} =
               live(build_conn(), unquote(path))
    end
  end

  describe "actions after mounting" do
    setup do
      host = %Player{id: Ecto.UUID.generate(), name: "Alice"}
      code = "LJNF"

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

      conn = Plug.Test.init_test_session(build_conn(), user_id: host.id, user_name: host.name)
      %{conn: conn, code: code, server: server, host: host}
    end

    test "leaving the lobby still takes the player home", %{conn: conn, code: code} do
      {:ok, view, _} = live(conn, "/wait/#{code}")
      :ok = Games.delete_game(code)
      render_click(view, "leave")
      assert_patch(view, "/")
    end

    test "starting a missing game redirects home", %{conn: conn, code: code} do
      {:ok, view, _} = live(conn, "/wait/#{code}")
      :ok = Games.delete_game(code)
      render_click(view, "start_game")
      assert_redirect(view, "/")
    end

    test "drawing after a game disappears redirects home", %{conn: conn, code: code} do
      :ok = Games.join_game(code, %Player{id: Ecto.UUID.generate(), name: "Bob"})
      :ok = Games.start_game(code)
      {:ok, view, _} = live(conn, "/game/#{code}")
      :ok = Games.delete_game(code)
      render_click(view, "draw_card", %{source: "draw_pile"})
      assert_redirect(view, "/")
    end

    @tag capture_log: true
    test "leaving the lobby is still rejected after play starts", %{code: code, host: host} do
      :ok = Games.join_game(code, %Player{id: Ecto.UUID.generate(), name: "Bob"})
      :ok = Games.start_game(code)
      game = Games.get(code)
      assert :already_started = Games.delete_player(code, host.id)
      assert Games.get(code) == game
      :ok = Games.delete_game(code)
    end

    test "marking ready after a game disappears redirects home", %{
      conn: conn,
      code: code,
      server: server
    } do
      :ok = Games.join_game(code, %Player{id: Ecto.UUID.generate(), name: "Bob"})
      :ok = Games.start_game(code)
      :sys.replace_state(server, fn game -> %{game | current_stage: :score} end)
      {:ok, view, _} = live(conn, "/scores/#{code}")
      :ok = Games.delete_game(code)
      render_click(view, "mark_ready")
      assert_redirect(view, "/")
    end

    test "the display uses the game from the URL when play starts", %{conn: conn, code: code} do
      :ok = Games.join_game(code, %Player{id: Ecto.UUID.generate(), name: "Bob"})
      {:ok, view, _} = live(conn, "/display/#{code}")
      :ok = Games.start_game(code)
      assert Games.get(code).current_stage == :play
      assert render(view) =~ "to draw"
      :ok = Games.delete_game(code)
    end

    test "a delayed game update redirects the display home", %{conn: conn, code: code} do
      {:ok, view, _} = live(conn, "/display/#{code}")
      :ok = Games.delete_game(code)
      send(view.pid, {:game_started, nil})
      assert_redirect(view, "/")
    end
  end
end
