defmodule Level10.PushNotifications do
  @moduledoc """
  Responsible for sending push notifications.
  """

  require Logger

  @retry_delay_ms 1_000

  defmodule APNS do
    @moduledoc """
    Push notifications adapter for Apple Push Notification service.
    """
    use Pigeon.Dispatcher, otp_app: :level10

    alias Pigeon.APNS.Notification

    @spec create(String.t(), String.t(), String.t() | nil) :: Notification.t()
    def create(device_token, message, collapse_id \\ nil) do
      topic = Application.get_env(:level10, :app_bundle_identifier)

      %Notification{
        collapse_id: collapse_id,
        device_token: device_token,
        payload: %{"aps" => %{"alert" => message, "sound" => "notify.wav"}},
        priority: 10,
        push_type: "alert",
        topic: topic
      }
    end
  end

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(_opts) do
    children = []

    apns_disabled = Application.get_env(:level10, APNS)[:disabled?]
    children = if apns_disabled, do: children, else: [APNS | children]

    opts = [name: __MODULE__, strategy: :one_for_one]
    Supervisor.start_link(children, opts)
  end

  @doc """
  Send a push notification asynchronously unless APNS is disabled.

  Retry once only when Pigeon confirms the notification was never sent.
  """
  @spec push(String.t(), String.t(), String.t() | nil) :: pid() | nil
  def push(device_token, message, collapse_id \\ nil) do
    unless Application.get_env(:level10, APNS)[:disabled?] do
      spawn(fn ->
        device_token
        |> APNS.create(message, collapse_id)
        |> deliver()
      end)
    end
  end

  @spec deliver(Pigeon.APNS.Notification.t()) :: :ok
  defp deliver(notification) do
    result =
      case APNS.push(notification) do
        %{response: :not_connected} ->
          Process.sleep(@retry_delay_ms)
          APNS.push(notification)

        result ->
          result
      end

    if result.response != :success do
      Logger.warning("APNS push failed: #{inspect(result.response)}")
    end

    :ok
  end
end
