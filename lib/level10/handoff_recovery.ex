defmodule Level10.HandoffRecovery do
  @moduledoc """
  Retry saved games that Horde did not start when a machine left.

  Give normal handoff time to finish, then let one surviving node check the
  registry and supervisor. Run outside StateHandoff because starting a game
  calls back into it to claim the snapshot.
  """

  use GenServer
  require Logger

  alias Level10.{ClusterReadiness, Games, StateHandoff}
  alias Level10.Games.{GameRegistry, GameSupervisor}

  @retry_ms 2_000
  @attempts 30
  @shutdown_seconds 30

  @doc "Watch for departures and check for unclaimed handoffs after the cluster settles."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ok = :net_kernel.monitor_nodes(true, node_type: :visible)
    {:ok, nil}
  end

  @impl true
  def handle_info({:nodedown, _, _}, state) do
    cutoff = NaiveDateTime.add(NaiveDateTime.utc_now(), -@shutdown_seconds)
    pending = if state, do: elem(state, 0), else: %{}

    # Remember the snapshot version, not just the join code. A later game
    # with the same code must never be started by this retry.
    candidates =
      for {code, {_, at}} <- StateHandoff.get(),
          not NaiveDateTime.before?(at, cutoff),
          into: pending,
          do: {code, at}

    schedule(candidates, @attempts)
  end

  def handle_info({:nodeup, _, _}, nil), do: {:noreply, nil}
  def handle_info({:nodeup, _, _}, state), do: {:noreply, state, @retry_ms}

  def handle_info(:timeout, {pending, attempts}) do
    schedule(retry(pending), attempts - 1)
  end

  @spec schedule(map(), non_neg_integer()) ::
          {:noreply, nil} | {:noreply, {map(), pos_integer()}, pos_integer()}
  defp schedule(pending, attempts) when pending == %{} or attempts == 0, do: {:noreply, nil}
  defp schedule(pending, attempts), do: {:noreply, {pending, attempts}, @retry_ms}

  @spec retry(map()) :: map()
  defp retry(pending) do
    nodes = Enum.sort([node() | Node.list()])
    saved = StateHandoff.get()
    remaining = Map.filter(pending, fn {code, at} -> match?({_, ^at}, saved[code]) end)

    cond do
      remaining == %{} -> %{}
      hd(nodes) != node() -> remaining
      not ClusterReadiness.joined?(expected_nodes(nodes)) -> remaining
      not registrations_complete?() -> remaining
      true -> Map.reject(remaining, fn {code, _} -> claimed?(nodes, code, saved[code]) end)
    end
  catch
    :exit, _ -> pending
    :error, {:erpc, _} -> pending
  end

  @spec expected_nodes([node()]) :: [String.t()]
  defp expected_nodes(nodes) do
    case Application.get_env(:level10, :cluster_discovery) do
      nil -> Enum.map(nodes, &Atom.to_string/1)
      {module, function, args} -> apply(module, function, args)
    end
  end

  # A missing name alone is insufficient: a live game can lose its registration.
  @spec registrations_complete?() :: boolean()
  defp registrations_complete? do
    children = Supervisor.which_children(GameSupervisor)
    registered = Horde.Registry.select(GameRegistry, [{{:_, :"$1", :_}, [], [:"$1"]}])
    MapSet.new(children, &elem(&1, 1)) == MapSet.new(registered)
  end

  @spec claimed?([node()], String.t(), tuple()) :: boolean()
  defp claimed?(nodes, code, snapshot) do
    cond do
      nodes != Enum.sort([node() | Node.list()]) ->
        false

      Enum.any?(nodes, &registered?(&1, code)) ->
        true

      Enum.all?(nodes, &(DeltaCrdt.get({StateHandoff.Crdt, &1}, code, 1_000) == snapshot)) ->
        restart(code)

      true ->
        false
    end
  end

  @spec registered?(node(), String.t()) :: boolean()
  defp registered?(peer, code) do
    :erpc.call(peer, Horde.Registry, :lookup, [GameRegistry, code], 1_000) != []
  end

  @spec restart(String.t()) :: boolean()
  defp restart(code) do
    case Games.recover_game(code) do
      {:ok, _} ->
        Logger.info("Recovered game #{code} from an unclaimed handoff")
        true

      {:error, _} ->
        Logger.warning("Could not recover game #{code}")
        false
    end
  end
end
