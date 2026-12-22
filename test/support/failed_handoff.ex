defmodule Level10.FailedHandoff do
  @moduledoc "Simulate a game whose original Horde child spec fails on a replacement machine."

  alias Level10.Games.{GameRegistry, GameServer}

  @doc "Start the real game server on the source, but reject Horde's initial restart elsewhere."
  @spec start_link(node(), GameServer.init_arg()) :: GameServer.on_start()
  def start_link(source, {code, _, _} = arg) when source == node() do
    GameServer.start_link(arg, name: {:via, Horde.Registry, {GameRegistry, code}})
  end

  def start_link(_, _), do: {:error, :unavailable}
end
