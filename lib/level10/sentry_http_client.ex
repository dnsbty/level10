defmodule Level10.SentryHTTPClient do
  @moduledoc "Sends Sentry events through a dedicated Finch pool."

  @behaviour Sentry.HTTPClient

  @doc "Starts the pool under Sentry's supervisor."
  @impl true
  @spec child_spec() :: Supervisor.child_spec()
  def child_spec, do: Finch.child_spec(name: __MODULE__)

  @doc "Posts an envelope and returns the HTTP response in Sentry's expected format."
  @impl true
  @spec post(String.t(), Sentry.HTTPClient.headers(), binary()) ::
          {:ok, Sentry.HTTPClient.status(), Sentry.HTTPClient.headers(), binary()}
          | {:error, term()}
  def post(url, headers, body) do
    request = Finch.build(:post, url, headers, body)

    with {:ok, response} <- Finch.request(request, __MODULE__) do
      {:ok, response.status, response.headers, response.body}
    end
  end
end
