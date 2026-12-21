defmodule Level10.SentryHTTPClientTest do
  use ExUnit.Case, async: true

  defmodule Receiver do
    @moduledoc false
    use Plug.Router

    plug :match
    plug :dispatch

    post "/envelope" do
      {:ok, body, conn} = read_body(conn)
      ["test"] = get_req_header(conn, "x-sentry-auth")

      conn
      |> put_resp_header("retry-after", "60")
      |> send_resp(429, body)
    end
  end

  test "the configured client forwards the envelope and preserves rate limit responses" do
    start_supervised!(
      {Plug.Cowboy, scheme: :http, plug: Receiver, ref: Receiver, ip: {127, 0, 0, 1}, port: 0}
    )

    url = "http://127.0.0.1:#{:ranch.get_port(Receiver)}/envelope"
    client = Sentry.Config.client()
    assert client == Level10.SentryHTTPClient

    assert {:ok, 429, headers, "event"} = client.post(url, [{"x-sentry-auth", "test"}], "event")
    assert {"retry-after", "60"} in headers
  end
end
