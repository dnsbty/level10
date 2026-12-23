defmodule Level10.Games.GameServer do
  @moduledoc """
  This module contains the logic for the servers that store the state of each
  game.

  A new server either creates a lobby or restores a handed-off game before
  serving requests. Horde uses the original child spec for both paths.

  This module should handle only the most basic logic, while
  `Level10.Games.Game` will contain the logic for manipulating the game state.
  """

  use GenServer
  alias Level10.Games
  alias Level10.Games.Card
  alias Level10.Games.Game
  alias Level10.Games.Player
  alias Level10.Games.Settings
  alias Level10.Presence
  alias Level10.PushNotifications
  alias Level10.StateHandoff
  require Logger

  @typedoc "Return values of `start*` functions"
  @type on_start :: {:ok, pid} | {:error, {:already_started, pid} | term}

  @typep event_type :: atom()

  @max_active_time 60 * 60 * 24
  @max_players 6
  @pickup_timeout 3_000
  @pickup_interval 100

  @type init_arg :: {Game.join_code(), Player.t(), Settings.t()} | {:recover, Game.join_code()}

  @spec start_link(init_arg(), GenServer.options()) :: on_start
  def start_link(arg, options \\ []) do
    GenServer.start_link(__MODULE__, arg, options)
  end

  @impl true
  def init({:recover, code}) do
    setup(code)

    case StateHandoff.pickup(code) do
      %Game{} = game -> {:ok, game}
      _ -> {:stop, :missing_handoff}
    end
  end

  def init({join_code, player, settings}) do
    setup(join_code)
    {:ok, {join_code, player, settings}, {:continue, :load_state}}
  end

  @spec setup(Game.join_code()) :: :ok
  defp setup(join_code) do
    Process.flag(:trap_exit, true)
    Process.put(:"$initial_call", {Game, :new, 2})
    Logger.metadata(game_id: join_code)
  end

  @impl true
  def handle_call(:active?, _from, game = %{updated_at: updated_at})
      when not is_nil(updated_at) do
    oldest_active_time =
      NaiveDateTime.utc_now() |> NaiveDateTime.add(@max_active_time * -1, :second)

    case NaiveDateTime.compare(game.updated_at, oldest_active_time) do
      :lt -> inactive(game)
      _ -> {:reply, true, game}
    end
  end

  def handle_call(:active?, _from, game), do: inactive(game)

  def handle_call({:add_to_table, {player_id, table_id, position, cards_to_add}}, _from, game) do
    case Game.add_to_table(game, player_id, table_id, position, cards_to_add) do
      {:ok, game} ->
        move = %{
          player_id: player_id,
          table_id: table_id,
          position: position,
          group: game.table[table_id][position],
          hand_count: game.hand_counts[player_id]
        }

        if cards_to_add != [] do
          Phoenix.PubSub.broadcast(
            Level10.PubSub,
            Games.card_moves_topic(game.join_code),
            {:table_move, move}
          )
        end

        broadcast(game.join_code, :hand_counts_updated, Game.hand_counts(game))
        broadcast(game.join_code, :table_updated, game.table)

        {:reply, {:ok, move}, maybe_complete_round(game, player_id)}

      error ->
        {:reply, error, game}
    end
  end

  def handle_call(:creator, _from, game) do
    {:reply, Game.creator(game), game}
  end

  def handle_call(:current_player, _from, game) do
    {:reply, game.current_player, game}
  end

  def handle_call(:current_round, _from, game) do
    {:reply, game.current_round, game}
  end

  def handle_call(:current_turn_drawn?, _from, game) do
    {:reply, game.current_turn_drawn?, game}
  end

  def handle_call({:delete_player, player_id}, _from, game) do
    case Game.delete_player(game, player_id) do
      {:ok, game} ->
        broadcast(game.join_code, :players_updated, game.players)
        {:reply, :ok, game}

      :empty_game ->
        Logger.info("Last player left game #{game.join_code}, requesting lobby deletion")
        {:reply, :empty_game, game}

      error ->
        {:reply, error, game}
    end
  end

  def handle_call({:discard, {player_id, card}}, _from, game) do
    with ^player_id <- game.current_player.id,
         %Game{} = game <- Game.discard(game, card) do
      broadcast_card_move(game, player_id, :discard, :discard_pile)
      broadcast(game.join_code, :hand_counts_updated, Game.hand_counts(game))
      broadcast(game.join_code, :new_discard_top, card)

      if Game.round_finished?(game, player_id) do
        {:reply, :ok, maybe_complete_round(game, player_id)}
      else
        broadcast(game.join_code, :skipped_players_updated, game.skipped_players)
        broadcast(game.join_code, :new_turn, game.current_player)
        notify_new_turn(game)
        {:reply, :ok, game}
      end
    else
      :needs_to_draw -> {:reply, :needs_to_draw, game}
      :invalid_stage -> {:reply, :invalid_stage, game}
      _ -> {:reply, :not_your_turn, game}
    end
  end

  def handle_call({:draw, {player_id, source}}, _from, game) do
    case Game.draw_card(game, player_id, source) do
      %Game{} = game ->
        broadcast_card_move(game, player_id, :draw, source)

        if source == :discard_pile do
          broadcast(game.join_code, :new_discard_top, Game.top_discarded_card(game))
        end

        broadcast(game.join_code, :hand_counts_updated, Game.hand_counts(game))
        broadcast(game.join_code, :current_turn_drawn?, true)
        [new_card | _] = game.hands[player_id]

        {:reply, new_card, game}

      error ->
        {:reply, error, game}
    end
  end

  def handle_call(:finished?, _from, game) do
    {:reply, game.current_stage == :finish, game}
  end

  def handle_call(:get, _from, game) do
    {:reply, game, game}
  end

  def handle_call({:get_for_player, player_id}, _from, game) do
    hands = if player_id, do: %{player_id => game.hands[player_id]}, else: %{}

    game_for_player = %{
      game
      | device_tokens: nil,
        hand_counts: Game.hand_counts(game),
        hands: hands,
        discard_pile: Enum.take(game.discard_pile, 1),
        draw_pile: []
    }

    {:reply, game_for_player, game}
  end

  def handle_call(:hand_counts, _from, game) do
    {:reply, Game.hand_counts(game), game}
  end

  def handle_call({:hand, player_id}, _from, game) do
    {:reply, game.hands[player_id], game}
  end

  def handle_call({:join, player}, _from, game) do
    with {:ok, updated_game} <- Game.put_player(game, player),
         true <- length(updated_game.players) <= @max_players do
      broadcast(game.join_code, :players_updated, updated_game.players)
      {:reply, :ok, updated_game}
    else
      :already_started ->
        {:reply, :already_started, game}

      _ ->
        {:reply, :full, game}
    end
  end

  def handle_call(:join_code, _from, game) do
    {:reply, game.join_code, game}
  end

  def handle_call(:levels, _from, game) do
    {:reply, game.levels, game}
  end

  def handle_call({:next_player, player_id}, _from, game) do
    {:reply, Game.next_player(game, player_id), game}
  end

  def handle_call({:player_exists?, player_id}, _from, game) do
    {:reply, Game.player_exists?(game, player_id), game}
  end

  def handle_call(:players, _from, game) do
    {:reply, game.players, game}
  end

  def handle_call(:players_ready, _from, game) do
    {:reply, game.players_ready, game}
  end

  def handle_call(:remaining_players, _from, game) do
    {:reply, game.remaining_players, game}
  end

  def handle_call(:round_started?, _from, game) do
    {:reply, game.current_stage == :play, game}
  end

  def handle_call(:round_winner, _from, game) do
    {:reply, Game.round_winner(game), game}
  end

  def handle_call(:scoring, _from, game) do
    {:reply, game.scoring, game}
  end

  def handle_call(:settings, _from, game) do
    {:reply, game.settings, game}
  end

  def handle_call({:skip_player, {player_id, player_to_skip}}, _from, game) do
    skip_card = Card.new(:skip)

    with ^player_id <- game.current_player.id,
         %Game{} = game <- Game.skip_player(game, player_to_skip),
         %Game{} = game <- Game.discard(game, skip_card) do
      broadcast_card_move(game, player_id, :discard, :discard_pile)
      broadcast(game.join_code, :hand_counts_updated, Game.hand_counts(game))
      broadcast(game.join_code, :new_discard_top, skip_card)
      broadcast(game.join_code, :skipped_players_updated, game.skipped_players)

      if Game.round_finished?(game, player_id) do
        {:reply, :ok, maybe_complete_round(game, player_id)}
      else
        broadcast(game.join_code, :new_turn, game.current_player)
        notify_new_turn(game)
        {:reply, :ok, game}
      end
    else
      :already_skipped -> {:reply, :already_skipped, game}
      :invalid_stage -> {:reply, :invalid_stage, game}
      :needs_to_draw -> {:reply, :needs_to_draw, game}
      _ -> {:reply, :not_your_turn, game}
    end
  end

  def handle_call(:skipped_players, _from, game) do
    {:reply, game.skipped_players, game}
  end

  def handle_call(:started?, _from, game) do
    {:reply, game.current_stage != :lobby, game}
  end

  def handle_call(:table, _from, game) do
    {:reply, game.table, game}
  end

  def handle_call({:table_cards, {player_id, player_table}}, _from, game) do
    case Game.set_player_table(game, player_id, player_table) do
      %Game{} = game ->
        broadcast(game.join_code, :hand_counts_updated, Game.hand_counts(game))
        broadcast(game.join_code, :table_updated, game.table)

        {:reply, :ok, maybe_complete_round(game, player_id)}

      error ->
        {:reply, error, game}
    end
  end

  def handle_call(:top_discarded_card, _from, game) do
    card = Game.top_discarded_card(game)
    {:reply, card, game}
  end

  @impl true
  def handle_cast({:player_ready, player_id}, game) do
    {status, game} = Game.mark_player_ready(game, player_id)

    with :all_ready <- status,
         {:ok, game} <- Game.start_round(game) do
      broadcast(game.join_code, :round_started, nil)
      {:noreply, game}
    else
      :game_over ->
        broadcast(game.join_code, :players_ready, game.players_ready)
        {:stop, :normal, {:game_over, game}}

      :ok ->
        broadcast(game.join_code, :players_ready, game.players_ready)
        {:noreply, game}
    end
  end

  def handle_cast({:put_device_token, player_id, device_token}, game) do
    game = Game.put_player_device_token(game, player_id, device_token)
    {:noreply, game}
  end

  def handle_cast({:remove_player, player_id}, game) do
    game = Game.remove_player(game, player_id)

    with status when status != :finish <- game.current_stage,
         true <- Game.all_ready?(game),
         {:ok, game} <- Game.start_round(game) do
      broadcast(game.join_code, :round_started, nil)
      {:noreply, game}
    else
      false ->
        broadcast(game.join_code, :player_removed, player_id)
        {:noreply, game}

      :finish ->
        broadcast(game.join_code, :player_removed, player_id)
        broadcast(game.join_code, :game_finished, nil)
        {:noreply, game}

      :game_over ->
        {:noreply, game}
    end
  end

  def handle_cast(:start_game, game) do
    case Game.start_game(game) do
      {:ok, game} ->
        Logger.info("Started game #{game.join_code}")
        broadcast(game.join_code, :game_started, nil)
        {:noreply, game}

      :invalid_stage ->
        {:noreply, game}

      :single_player ->
        broadcast(game.join_code, :start_error, :single_player)
        {:noreply, game}
    end
  end

  def handle_cast({:update, fun}, state) do
    Logger.info("Directly updating state for game #{state.join_code}")
    {:noreply, fun.(state)}
  end

  @impl true
  def handle_continue(:load_state, {join_code, player, settings}) do
    case StateHandoff.pickup_for_start(join_code) do
      nil ->
        Logger.info("Creating new game #{join_code}")
        {:noreply, Game.new(join_code, player, settings)}

      :pending ->
        # Wait in the game process, never in Horde or the shared handoff server.
        Logger.info("Waiting for handoff of existing game #{join_code}")
        await_handoff(join_code, System.monotonic_time(:millisecond) + @pickup_timeout)

      %Game{} = game ->
        {:noreply, game}
    end
  end

  @spec await_handoff(Game.join_code(), integer()) :: {:noreply, Game.t()} | {:stop, :normal, nil}
  defp await_handoff(code, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      Process.sleep(@pickup_interval)

      case StateHandoff.pickup_for_start(code) do
        %Game{} = game -> {:noreply, game}
        _ -> await_handoff(code, deadline)
      end
    else
      Logger.warning(
        "No handoff for existing game #{code}, stopping without creating a lobby (stage=unknown reason=handoff_timeout)"
      )

      {:stop, :normal, nil}
    end
  end

  # Handle exits whenever a name conflict occurs
  @impl true
  def handle_info({:EXIT, _pid, {:name_conflict, _, _, _}}, game), do: {:stop, :shutdown, game}
  def handle_info({:EXIT, _pid, :shutdown}, game), do: {:noreply, game}

  # Only the final ready action signals game over. A finished game can also
  # be stopped externally, for example by the inactivity reaper.
  @impl true
  def terminate(:normal, {:game_over, game}), do: log_normal_stop(game, :game_over)
  def terminate(:normal, %Game{} = game), do: log_normal_stop(game, :normal)
  def terminate(:normal, _unloaded), do: :ok

  # Called when a SIGTERM is received to begin the handoff process for moving
  # game state to other nodes
  def terminate(reason, %{join_code: join_code} = game) do
    Logger.info(
      "Terminating game #{join_code} for handoff stage=#{game.current_stage} reason=#{inspect(reason)}"
    )

    StateHandoff.handoff(join_code, game)
  end

  # Private Functions

  @spec log_normal_stop(Game.t(), atom()) :: :ok
  defp log_normal_stop(game, reason) do
    Logger.info(
      "Stopped game #{game.join_code} without handoff stage=#{game.current_stage} reason=#{reason}"
    )
  end

  # The reaper stops the process separately, so record the check as a decision,
  # not proof that the process was deleted.
  @spec inactive(Game.t()) :: {:reply, false, Game.t()}
  defp inactive(game) do
    Logger.info(
      "Game #{game.join_code} eligible for inactive cleanup stage=#{game.current_stage}"
    )

    {:reply, false, game}
  end

  @spec broadcast_card_move(Game.t(), Player.id(), :draw | :discard, :draw_pile | :discard_pile) ::
          :ok | {:error, term()}
  defp broadcast_card_move(game, player_id, action, source) do
    # Keep stock faces and full hands private, and leave existing channel events intact.
    move = %{
      action: action,
      source: source,
      player_id: player_id,
      hand_count: length(game.hands[player_id]),
      discard_top: Game.top_discarded_card(game)
    }

    Phoenix.PubSub.broadcast(
      Level10.PubSub,
      Games.card_moves_topic(game.join_code),
      {:card_move, move}
    )
  end

  @spec broadcast(Game.join_code(), event_type(), term()) :: :ok | {:error, term()}
  defp broadcast(join_code, event_type, event) do
    Phoenix.PubSub.broadcast(Level10.PubSub, "game:" <> join_code, {event_type, event})
  end

  @spec broadcast_game_complete(Game.t(), Player.id()) :: :ok | {:error, term()}
  defp broadcast_game_complete(game, player_id) do
    player = Enum.find(game.players, &(&1.id == player_id))
    broadcast(game.join_code, :game_finished, player)
  end

  @spec broadcast_round_complete(Game.t(), Player.id()) :: :ok | {:error, term()}
  defp broadcast_round_complete(game, player_id) do
    player = Enum.find(game.players, &(&1.id == player_id))
    broadcast(game.join_code, :round_finished, player)
  end

  @spec maybe_complete_round(Game.t(), Player.id()) :: Game.t()
  defp maybe_complete_round(game, player_id) do
    with true <- Game.round_finished?(game, player_id),
         %{current_stage: :finish} = game <- Game.complete_round(game) do
      broadcast_game_complete(game, player_id)
      notify_game_over(game)
      game
    else
      false ->
        game

      game ->
        broadcast_round_complete(game, player_id)
        notify_round_finished(game)
        game
    end
  end

  @spec notify_game_over(Game.t()) :: no_return
  defp notify_game_over(game) do
    %{device_tokens: device_tokens, join_code: join_code} = game

    for {player_id, device_token} <- device_tokens do
      if !Presence.player_connected?(join_code, player_id) do
        message = "The game is over. Check out the final scores!"
        PushNotifications.push(device_token, message, join_code)
      end
    end
  end

  @spec notify_new_turn(Game.t()) :: no_return
  defp notify_new_turn(game) do
    %{current_player: current_player, device_tokens: device_tokens, join_code: join_code} = game

    with device_token when not is_nil(device_token) <- device_tokens[current_player.id],
         false <- Presence.player_connected?(join_code, current_player.id) do
      PushNotifications.push(device_token, "It's your turn!", join_code)
    end
  end

  @spec notify_round_finished(Game.t()) :: no_return
  defp notify_round_finished(game) do
    %{device_tokens: device_tokens, join_code: join_code} = game

    for {player_id, device_token} <- device_tokens do
      if !Presence.player_connected?(join_code, player_id) do
        message = "The round is over. Check out the new scores!"
        PushNotifications.push(device_token, message, join_code)
      end
    end
  end
end
