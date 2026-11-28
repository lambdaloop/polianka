defmodule Polianka.Session.GateToolContextTest do
  @moduledoc "A slow tool context (its topic folder lookup on a slow disk) stalls its own call, never the session process."
  use ExUnit.Case, async: false

  alias Polianka.Session.Server.Gate

  setup do
    Application.put_env(:polianka, :test_topic_folder_delay_ms, 1_500)
    on_exit(fn -> Application.delete_env(:polianka, :test_topic_folder_delay_ms) end)
    :ok
  end

  test "run_custom returns at once while a slow topic folder lookup runs in the tool task" do
    d = %{
      id: "s_gate_ctx_test",
      topic: "gate-ctx-test",
      cwd: System.tmp_dir!(),
      role: nil,
      tool_ctx: nil,
      tool_tasks: %{}
    }

    t0 = System.monotonic_time(:millisecond)
    d2 = Gate.run_custom(d, "sdk-1", "hub_claim", %{})
    returned_in = System.monotonic_time(:millisecond) - t0

    assert returned_in < 500, "run_custom waited #{returned_in} ms for the tool context"

    [ref] = Map.keys(d2.tool_tasks)
    assert_receive {^ref, _result}, 10_000
    assert System.monotonic_time(:millisecond) - t0 >= 1_400
  end
end
