defmodule Level10.RegistryMembership do
  @moduledoc """
  Keep game registry membership during staggered cluster joins.

  Horde can learn about a member through replication before Erlang connects
  to it directly. Replacing membership with Node.list() on every connection
  would remove that member and delete its live games' registrations.
  """

  use GenServer

  alias Level10.Games.GameRegistry

  @doc "Track connections to the game registry, including peers already connected at startup."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_) do
    :ok = :net_kernel.monitor_nodes(true, node_type: :visible)
    {:ok, monitor_registry()}
  end

  @impl true
  def handle_info({:nodeup, _, _}, ref) do
    sync_members()
    {:noreply, ref}
  end

  def handle_info({:nodedown, peer, _}, ref) do
    sync_members(peer)
    {:noreply, ref}
  end

  def handle_info({:DOWN, ref, :process, _, _}, ref) do
    Process.send_after(self(), :monitor_registry, 100)
    {:noreply, nil}
  end

  def handle_info(:monitor_registry, nil), do: {:noreply, monitor_registry()}

  @spec monitor_registry() :: reference()
  defp monitor_registry do
    ref = Process.monitor(GameRegistry)
    sync_members()
    ref
  end

  @spec sync_members(node() | nil) :: :ok
  defp sync_members(departed \\ nil) do
    known = Horde.Cluster.members(GameRegistry)
    connected = for peer <- [node() | Node.list()], do: {GameRegistry, peer}
    members = Enum.uniq(connected ++ List.delete(known, {GameRegistry, departed}))
    :ok = Horde.Cluster.set_members(GameRegistry, members)
  catch
    # A registry restart triggers a fresh sync through the process monitor.
    :exit, {:noproc, _} -> :ok
  end
end
