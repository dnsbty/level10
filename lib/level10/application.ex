defmodule Level10.Application do
  @moduledoc false

  use Application

  def start(_type, _args) do
    topologies = Application.get_env(:level10, :cluster_topologies, [])

    children = [
      Level10.PromEx,
      Level10.HandoffPeers,
      Level10.StateHandoff,
      {Horde.DynamicSupervisor,
       [
         name: Level10.Games.GameSupervisor,
         distribution_strategy: Level10.GameDistribution,
         shutdown: 5000,
         strategy: :one_for_one,
         members: :auto
       ]},
      {Horde.Registry,
       name: Level10.Games.GameRegistry, keys: :unique, listeners: [Level10.StateHandoff]},
      Level10.RegistryMembership,
      {Cluster.Supervisor, [topologies, [name: Level10.ClusterSupervisor]]},
      {Phoenix.PubSub, name: Level10.PubSub},
      Level10.Presence,
      Level10.Telemetry,
      Level10.Reaper,
      Level10.TerminationMonitor,
      Level10.HandoffRecovery,
      Level10.PushNotifications,
      {Level10.ClusterReadiness, Application.get_env(:level10, :cluster_discovery)},
      Level10Web.Endpoint
    ]

    opts = [strategy: :one_for_one, name: Level10.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  def config_change(changed, _new, removed) do
    Level10Web.Endpoint.config_change(changed, removed)
    :ok
  end
end
