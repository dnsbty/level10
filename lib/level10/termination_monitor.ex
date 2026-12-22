defmodule Level10.TerminationMonitor do
  @moduledoc """
  This server runs with the sole purpose of notifying other processes when a
  SIGTERM has been received.
  """

  use GenServer
  require Logger
  alias Level10.StateHandoff

  @notice_window_ms 500

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc false
  def init(_) do
    Process.flag(:trap_exit, true)
    {:ok, :running}
  end

  def terminate(_reason, _state) do
    Logger.debug(fn -> "[TerminationMonitor] SIGTERM received. Preparing for shutdown." end)
    StateHandoff.prepare_for_shutdown()

    # Fly signals the outgoing machines a little apart. Give their notices
    # time to reach the cluster before Horde starts redistributing games.
    if Node.list() != [], do: Process.sleep(@notice_window_ms)
    :ok
  end
end
