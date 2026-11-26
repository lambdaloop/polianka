defmodule Polianka.Commands.UnknownAckTest do
  use ExUnit.Case, async: false

  defmodule FakeCore do
    def command(_edge, _id, _frame, _timeout), do: {:ok, "pending"}
    def command_status(_id), do: %{"status" => "unknown"}
  end

  setup do
    Application.put_env(:polianka, :test_edge_core, FakeCore)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
  end

  test "G3 a command the edge reports unknown after a crash is final at once, not a 30 s timeout" do
    t0 = System.monotonic_time(:millisecond)
    assert {:error, "unknown" <> _} = Polianka.Commands.Native.command("edge-a", "c1", %{"op" => "abort"}, 30_000)
    assert System.monotonic_time(:millisecond) - t0 < 2_000
  end
end
