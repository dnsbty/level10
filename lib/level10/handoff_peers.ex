defmodule Level10.HandoffPeers do
  @moduledoc """
  Track explicit retirement notices without changing CRDT membership.

  Use a separate registered name so older releases that don't understand the
  notice safely ignore it. Game processes can check the table concurrently.
  """
  use GenServer

  @doc "Start tracking peers before the game supervisor starts."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Mark this node as retiring locally and on connected peers."
  @spec announce_shutdown() :: :ok
  def announce_shutdown do
    GenServer.abcast(__MODULE__, {:retiring, node()})
    :ok
  end

  @doc "Check for an explicit shutdown notice before placement or handoff confirmation."
  @spec retiring?(node()) :: boolean()
  def retiring?(peer) do
    :ets.member(__MODULE__, peer)
  rescue
    # Fall back to normal placement and confirmation during a tracker restart.
    ArgumentError -> false
  end

  @impl true
  def init(_) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    :ok = :net_kernel.monitor_nodes(true, node_type: :visible)
    {:ok, nil}
  end

  @impl true
  def handle_cast({:retiring, peer}, state) do
    # Outlast Fly's 15s shutdown and any in-flight calls, but bound stale notices.
    notice = {peer, make_ref()}
    :ets.insert(__MODULE__, notice)
    Process.send_after(self(), {:forget, notice}, 30_000)
    {:noreply, state}
  end

  @impl true
  def handle_info({:nodedown, peer, _}, state) do
    # Discovery may already be stopped. Reconnect once per lost connection,
    # independently of how many games are waiting for a replica.
    if retiring?(node()) and not retiring?(peer) do
      Task.start(fn -> Node.connect(peer) end)
    end

    {:noreply, state}
  end

  def handle_info({:nodeup, peer, _}, state) do
    :ets.delete(__MODULE__, peer)
    if retiring?(node()), do: GenServer.cast({__MODULE__, peer}, {:retiring, node()})
    {:noreply, state}
  end

  def handle_info({:forget, notice}, state) do
    :ets.delete_object(__MODULE__, notice)
    {:noreply, state}
  end
end
