defmodule Level10.ClusterReadiness do
  @moduledoc """
  Gate Fly's blue-green health check until this machine joins the existing cluster.
  Only check during startup so a new arrival cannot take healthy machines out of service.
  """

  use GenServer
  require Logger

  alias Level10.Games.{GameRegistry, GameSupervisor}
  alias Level10.StateHandoff

  @doc "Start the readiness check. Local environments without Fly DNS are ready immediately."
  @spec start_link(mfa() | nil) :: GenServer.on_start()
  def start_link(discovery), do: GenServer.start_link(__MODULE__, discovery, name: __MODULE__)

  @doc "Return false while discovery or replication is still in progress."
  @spec ready?() :: boolean()
  def ready? do
    GenServer.call(__MODULE__, :ready?, 1_000)
  catch
    :exit, _ -> false
  end

  @impl true
  def init(nil), do: {:ok, :ready}

  def init(discovery) do
    send(self(), :check)
    {:ok, {discovery, nil}}
  end

  @impl true
  def handle_call(:ready?, _from, state), do: {:reply, state == :ready, state}

  @impl true
  def handle_info(:check, {{module, function, args} = discovery, previous}) do
    expected = Enum.sort(apply(module, function, args))

    # Recheck across a full libcluster polling interval before accepting a new roster.
    cond do
      not joined?(expected) ->
        Process.send_after(self(), :check, 1_000)
        {:noreply, {discovery, nil}}

      expected != previous ->
        Process.send_after(self(), :check, 5_000)
        {:noreply, {discovery, expected}}

      true ->
        Logger.info("Joined game cluster with #{length(expected)} machine(s)")
        {:noreply, :ready}
    end
  end

  @doc "List the running Fly machines using the same names as libcluster."
  @spec fly_nodes(String.t()) :: [String.t()]
  def fly_nodes(app) do
    for ip <- :inet_res.lookup(~c"#{app}.internal", :in, :aaaa) do
      "#{app}@#{:inet.ntoa(ip)}"
    end
  end

  @doc "Require a DNS record for this machine and matching game services on every listed node."
  @spec joined?([String.t()]) :: boolean()
  def joined?(expected) do
    nodes = [node() | Node.list()]
    names = Enum.map(nodes, &Atom.to_string/1)

    Enum.sort(expected) == Enum.sort(names) and
      members_ready?(nodes, GameRegistry) and members_ready?(nodes, GameSupervisor) and
      replicated?(nodes)
  end

  @spec members_ready?([node()], module()) :: boolean()
  defp members_ready?(nodes, service) do
    members = Enum.map(nodes, &{service, &1})

    Enum.all?(:erpc.multicall(nodes, Horde.Cluster, :members, [service], 500), fn
      {:ok, actual} -> members -- actual == []
      _ -> false
    end)
  end

  @spec replicated?([node()]) :: boolean()
  defp replicated?(nodes) do
    count = Horde.Registry.count(GameRegistry)

    is_integer(count) and
      Enum.all?(
        :erpc.multicall(nodes, Horde.Registry, :count, [GameRegistry], 500),
        &(&1 == {:ok, count})
      ) and
      Enum.all?(
        :erpc.multicall(nodes, Horde.DynamicSupervisor, :count_children, [GameSupervisor], 500),
        fn
          {:ok, %{active: ^count}} -> true
          _ -> false
        end
      ) and
      Enum.all?(:erpc.multicall(nodes, Process, :whereis, [StateHandoff.Crdt], 500), fn
        {:ok, pid} -> is_pid(pid)
        _ -> false
      end)
  end
end
