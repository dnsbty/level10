defmodule Level10Web.MissingGameTest do
  use ExUnit.Case
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Level10Web.Endpoint

  for path <- ~w(/scores/F5IK /game/F5IK /display/F5IK /wait/F5IK) do
    test "redirects home with an explanation for #{path}" do
      assert {:error,
              {:redirect, %{to: "/", flash: %{"error" => "This game is no longer available."}}}} =
               live(build_conn(), unquote(path))
    end
  end
end
