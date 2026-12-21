defmodule Level10Web.HealthController do
  use Level10Web, :controller

  @doc "Report whether this machine has joined the game cluster."
  @spec index(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def index(conn, _params) do
    if Level10.ClusterReadiness.ready?() do
      json(conn, %{healthy: true})
    else
      conn |> put_status(:service_unavailable) |> json(%{healthy: false})
    end
  end
end
