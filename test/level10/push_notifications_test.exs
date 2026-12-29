defmodule Level10.PushNotificationsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Level10.PushNotifications
  alias Level10.PushNotifications.APNS

  test "skips delivery when APNS is disabled" do
    assert is_nil(PushNotifications.push("token", "message"))
  end

  describe "push/3" do
    setup do
      config = Application.fetch_env!(:level10, APNS)
      on_exit(fn -> Application.put_env(:level10, APNS, config) end)
      Application.put_env(:level10, APNS, disabled?: false)

      # Receive Pigeon's requests in the test process without contacting Apple.
      {:ok, _} = Pigeon.Registry.register(APNS)
      :ok
    end

    test "retries an unsent notification once and stays quiet on success" do
      assert capture_log(fn -> deliver([:not_connected, :success]) end) == ""
    end

    test "logs a second disconnect without exposing the notification" do
      log = capture_log(fn -> deliver([:not_connected, :not_connected]) end)
      assert log =~ "APNS push failed: :not_connected"
      refute log =~ "private-token"
      refute log =~ "private-message"
    end

    test "does not retry ambiguous or rejected deliveries" do
      for response <- [:timeout, :bad_device_token] do
        assert capture_log(fn -> deliver([response]) end) =~
                 "APNS push failed: #{inspect(response)}"
      end
    end
  end

  @spec deliver([atom()]) :: :ok
  defp deliver(responses) do
    pid = PushNotifications.push("private-token", "private-message", "ABCD")
    ref = Process.monitor(pid)

    for response <- responses do
      assert_receive {:"$push", notification}, 2_000
      assert notification.device_token == "private-token"
      assert notification.collapse_id == "ABCD"
      assert notification.payload["aps"]["alert"] == "private-message"
      notification.__meta__.on_response.(%{notification | response: response})
    end

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2_000
    refute_received {:"$push", _}
    :ok
  end
end
