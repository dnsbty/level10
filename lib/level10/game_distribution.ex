defmodule Level10.GameDistribution do
  @moduledoc """
  Keep games off retiring machines while Horde's membership updates propagate.

  Shutdown notices affect placement only. Horde still manages membership and
  replication, and HandoffRecovery can retry a missed restart after cutover.
  """

  @behaviour Horde.DistributionStrategy

  alias Horde.DistributionStrategy
  alias Horde.UniformDistribution
  alias Level10.HandoffPeers

  @doc "Use Horde's usual placement among members that haven't announced shutdown."
  @impl true
  @spec choose_node(Supervisor.child_spec(), [DistributionStrategy.member()]) ::
          {:ok, DistributionStrategy.member()} | {:error, :no_alive_nodes}
  def choose_node(spec, members) do
    candidates = Enum.reject(members, fn %{name: {_, peer}} -> HandoffPeers.retiring?(peer) end)
    UniformDistribution.choose_node(spec, candidates)
  end

  @doc "Preserve Horde's uniform distribution quorum policy."
  @impl true
  @spec has_quorum?([DistributionStrategy.member()]) :: boolean()
  defdelegate has_quorum?(members), to: UniformDistribution
end
