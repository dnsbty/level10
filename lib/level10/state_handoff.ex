defmodule Level10.StateHandoff do
  @moduledoc """
  Whenever a SIGTERM is received, this GenServer is used to store the state of
  the games on the local node across the entire cluster so that it can be
  replicated in new nodes once this one goes down.
  """

  use GenServer
  require Logger

  alias Level10.Games.Game
  alias Level10.Games.GameRegistry
  alias Level10.HandoffPeers
  alias Level10.StateHandoff.Crdt

  @sync_interval 100
  @handoff_timeout 3_000

  @registration_grace 60_000
  @replica_grace 5_000

  @max_active_time 60 * 60

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  # Client (Public)

  @doc """
  Reset the current state of the CRDT
  """
  def clear do
    GenServer.cast(__MODULE__, :clear)
  end

  @doc """
  Get the current state of the CRDT. Used mostly for debugging purposes.
  """
  def get do
    GenServer.call(__MODULE__, :get)
  end

  @doc """
  Store a game and wait for each non-retiring peer to receive it before Horde restarts it.
  Wait in the game process so other games can publish their state concurrently.
  """
  @spec handoff(Game.join_code(), Game.t()) :: :ok | {:error, :unconfirmed}
  def handoff(join_code, game) do
    deadline = System.monotonic_time(:millisecond) + @handoff_timeout
    terminating = GenServer.call(__MODULE__, {:handoff, join_code, game})
    await_replicas(join_code, game, deadline, terminating, [])
  end

  # Recheck membership between attempts. A peer may join, disconnect or announce
  # retirement while the snapshots are syncing. Local restarts can use our own copy.
  @spec await_replicas(Game.join_code(), Game.t(), integer(), boolean(), [node()]) ::
          :ok | {:error, :unconfirmed}
  defp await_replicas(code, game, deadline, terminating, confirmed) do
    peers = surviving_peers()
    confirmed = Enum.filter(confirmed, &(&1 in peers))
    pending = peers -- confirmed
    remaining = deadline - System.monotonic_time(:millisecond)

    cond do
      pending == [] and (confirmed != [] or not terminating) ->
        :ok

      remaining <= 0 ->
        handoff_timeout(code, terminating, confirmed, pending)

      true ->
        received = Enum.filter(pending, &replicated?(&1, code, game, deadline))
        if received != pending or peers == [], do: Process.sleep(min(@sync_interval, remaining))
        await_replicas(code, game, deadline, terminating, confirmed ++ received)
    end
  end

  @spec handoff_timeout(Game.join_code(), boolean(), [node()], [node()]) ::
          :ok | {:error, :unconfirmed}
  defp handoff_timeout(code, true, [], _pending),
    do: GenServer.call(__MODULE__, {:unconfirmed, code})

  defp handoff_timeout(code, _terminating, _confirmed, pending) do
    Logger.warning(
      "Handoff of game #{code} to #{inspect(pending)} exceeded #{@handoff_timeout} ms"
    )
  end

  @spec surviving_peers() :: [node()]
  defp surviving_peers, do: Enum.reject(Node.list(), &HandoffPeers.retiring?/1)

  @spec replicated?(node(), Game.join_code(), Game.t(), integer()) :: boolean()
  defp replicated?(peer, code, game, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    remaining > 0 and match?({^game, _}, DeltaCrdt.get({Crdt, peer}, code, remaining))
  catch
    :exit, _ -> false
  end

  @doc """
  Pick up the stored game for the given join code from within the CRDT
  """
  @spec pickup(Game.join_code()) :: Game.t() | nil
  def pickup(join_code) do
    GenServer.call(__MODULE__, {:pickup, join_code, :shared_only})
  end

  @doc "Distinguish a new lobby from an existing game awaiting its state during relocation."
  @spec pickup_for_start(Game.join_code()) :: Game.t() | nil | :pending
  def pickup_for_start(join_code) do
    GenServer.call(__MODULE__, {:pickup, join_code, :relocation})
  end

  @doc """
  Notify the CRDT that shutdown is imminent, and that new processes should no
  longer be picked up.
  """
  @spec prepare_for_shutdown() :: :ok
  def prepare_for_shutdown do
    HandoffPeers.announce_shutdown()
    GenServer.cast(__MODULE__, :prepare_for_shutdown)
  end

  @doc """
  For some reason, games sometimes get stuck in the CRDT. This removes them if
  they've been waiting to be picked up for an hour or more.
  """
  def reap do
    GenServer.cast(__MODULE__, :reap)
  end

  @doc """
  Returns the number of games currently stored in the CRDT.
  """
  @spec size :: non_neg_integer
  def size do
    GenServer.call(__MODULE__, :size)
  catch
    :exit, _ -> 0
  end

  @doc "Keep new games from reusing a code while a previous owner is handing it off."
  @spec reserved?(Game.join_code()) :: boolean()
  def reserved?(code), do: GenServer.call(__MODULE__, {:reserved?, code})

  @doc "Keep a brief local copy in case another receiver consumes the replicated save first."
  @spec remember_replicas([DeltaCrdt.diff()]) :: :ok
  def remember_replicas(diffs) do
    for {:add, code, snapshot} <- diffs do
      send(__MODULE__, {:replica, code, snapshot})
    end

    :ok
  end

  # Server (Private)

  @doc false
  def init(_) do
    # A rolling restart can move the entire roster at once. The default caps a sync at 200.
    {:ok, _} =
      DeltaCrdt.start_link(DeltaCrdt.AWLWWMap,
        name: Crdt,
        on_diffs: {__MODULE__, :remember_replicas, []},
        sync_interval: @sync_interval,
        max_sync_size: :infinite
      )

    # Register to receive messages when nodes enter and leave the cluster
    :net_kernel.monitor_nodes(true, node_type: :visible)

    # connect to the CRDTs on the other nodes
    update_neighbors()

    {:ok,
     %{
       terminating: false,
       warned_no_peers: false,
       reported_failure: false,
       remote: %{},
       replicas: %{}
     }}
  end

  @doc false
  def handle_call(:get, _from, state) do
    crdt = DeltaCrdt.to_map(Crdt)
    {:reply, crdt, state}
  end

  def handle_call({:handoff, join_code, game}, _from, state) do
    Logger.info(
      "[StateHandoff] Adding game #{join_code} to the CRDT with current stage: #{game.current_stage}"
    )

    case DeltaCrdt.get(Crdt, join_code) do
      nil ->
        DeltaCrdt.put(Crdt, join_code, {game, NaiveDateTime.utc_now()})
        Logger.info("[StateHandoff] Added game #{join_code} to CRDT")
        :telemetry.execute([:level10, :state_handoff, :added], %{}, %{join_code: join_code})

      _game ->
        Logger.info("[StateHandoff] Game #{join_code} already exists in the CRDT")
    end

    if state.terminating and surviving_peers() == [] and not state.warned_no_peers do
      Logger.warning("Shutting down with games to hand off but no non-retiring peers connected")
      {:reply, true, %{state | warned_no_peers: true}}
    else
      {:reply, state.terminating, state}
    end
  end

  def handle_call({:unconfirmed, code}, _from, state) do
    unless state.reported_failure do
      Logger.error(
        "Shutdown handoff failed: no surviving replica confirmed within #{@handoff_timeout} ms for game #{code}. Games may be lost."
      )
    end

    {:reply, {:error, :unconfirmed}, %{state | reported_failure: true}}
  end

  def handle_call({:reserved?, code}, _from, state) do
    reserved =
      Map.has_key?(state.remote, code) or Map.has_key?(state.replicas, code) or
        DeltaCrdt.get(Crdt, code) != nil

    {:reply, reserved, state}
  end

  def handle_call({:pickup, join_code, mode}, _from, state) do
    game = DeltaCrdt.get(Crdt, join_code)

    cond do
      is_nil(game) and mode == :relocation and Map.has_key?(state.remote, join_code) ->
        {:reply, local_replica(state.replicas, join_code), state}

      is_nil(game) ->
        {:reply, nil, state}

      state.terminating ->
        Logger.info("[StateHandoff] Temporarily picked up game #{join_code}")
        event = [:level10, :state_handoff, :temporary_pickup]
        :telemetry.execute(event, %{}, %{join_code: join_code})
        {game, _} = game
        {:reply, game, state}

      true ->
        Logger.info("[StateHandoff] Picked up game #{join_code}")
        DeltaCrdt.delete(Crdt, join_code)
        :telemetry.execute([:level10, :state_handoff, :pickup], %{}, %{join_code: join_code})
        {game, _} = game
        {:reply, game, state}
    end
  end

  def handle_call(:size, _from, state) do
    size = Crdt |> DeltaCrdt.to_map() |> map_size()
    {:reply, size, state}
  end

  @doc false
  def handle_cast(:clear, state) do
    for {key, _} <- DeltaCrdt.to_map(Crdt) do
      DeltaCrdt.delete(Crdt, key)
    end

    {:noreply, %{state | replicas: %{}}}
  end

  def handle_cast(:prepare_for_shutdown, state) do
    {:noreply, %{state | terminating: true}}
  end

  def handle_cast(:reap, state) do
    oldest_active_time =
      NaiveDateTime.utc_now() |> NaiveDateTime.add(@max_active_time * -1, :second)

    for {join_code, {_, inserted_at}} <- DeltaCrdt.to_map(Crdt),
        :lt == NaiveDateTime.compare(inserted_at, oldest_active_time) do
      DeltaCrdt.delete(Crdt, join_code)
    end

    {:noreply, state}
  end

  @doc false
  def handle_info({:replica, code, {_, at} = snapshot}, state) do
    Process.send_after(self(), {:expire, code, at}, @replica_grace)
    {:noreply, put_in(state.replicas[code], snapshot)}
  end

  def handle_info({:expire, code, at}, state) do
    case state.replicas[code] do
      {_, ^at} -> {:noreply, %{state | replicas: Map.delete(state.replicas, code)}}
      _ -> {:noreply, state}
    end
  end

  # Horde reuses the original creation arguments during relocation. Remember
  # remote games even after their old registration disappears so a restart
  # cannot mistake a late snapshot for a request to create a lobby.
  def handle_info({:register, GameRegistry, code, pid, _}, state) when node(pid) != node() do
    {:noreply, put_in(state.remote[code], pid)}
  end

  def handle_info({:register, GameRegistry, _, _, _}, state), do: {:noreply, state}

  def handle_info({:unregister, GameRegistry, code, pid}, state) do
    if state.remote[code] == pid do
      Process.send_after(self(), {:forget, code, pid}, @registration_grace)
    end

    {:noreply, state}
  end

  def handle_info({:forget, code, pid}, state) do
    if state.remote[code] == pid do
      {:noreply, %{state | remote: Map.delete(state.remote, code)}}
    else
      {:noreply, state}
    end
  end

  # Handle the message received when a new node joins the cluster
  def handle_info({:nodeup, _node, _node_type}, state) do
    update_neighbors()
    {:noreply, state}
  end

  # Handle the message received when a node leaves the cluster
  def handle_info({:nodedown, _node, _node_type}, state) do
    update_neighbors()
    {:noreply, state}
  end

  @spec local_replica(map(), Game.join_code()) :: Game.t() | :pending
  defp local_replica(replicas, code) do
    case replicas[code] do
      nil ->
        :pending

      {game, _} ->
        Logger.info("Restoring game #{code} from the local handoff replica")
        game
    end
  end

  @spec update_neighbors :: :ok
  defp update_neighbors do
    neighbors = for node <- Node.list(), do: {Crdt, node}
    Logger.debug(fn -> "[StateHandoff] Setting neighbors to #{inspect(neighbors)}" end)
    DeltaCrdt.set_neighbours(Crdt, neighbors)
  end
end
