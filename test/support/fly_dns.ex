defmodule Level10.FlyDNS do
  @moduledoc "Simulate Fly removing a connected peer from DNS on an isolated test node."

  @doc "Run the production DNS strategy with an empty answer after discovering the given peer."
  @spec poll_without(node()) :: :ok
  def poll_without(peer) do
    System.put_env(%{
      "FLY_APP_NAME" => "level10",
      "SECRET_KEY_BASE" => "test",
      "ADMIN_USERNAME" => "test",
      "ADMIN_PASSWORD" => "test",
      "DISABLE_APNS" => "true",
      "DISABLE_SENTRY" => "true"
    })

    config = Config.Reader.read!(Path.expand("../../config/runtime.exs", __DIR__), env: :prod)
    topology = config[:level10][:cluster_topologies][:level10]

    state = %Cluster.Strategy.State{
      topology: :level10,
      config: Keyword.put(topology[:config], :resolver, fn _ -> [] end),
      connect: {:net_kernel, :connect_node, []},
      disconnect: {:erlang, :disconnect_node, []},
      list_nodes: {:erlang, :nodes, [:connected]},
      meta: MapSet.new([peer])
    }

    {:ok, _} = topology[:strategy].init([state])
    :ok
  end
end
