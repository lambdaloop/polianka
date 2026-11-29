defmodule Polianka.Session.GateCheckpointBoundTest do
  @moduledoc "A studio checkpoint that hangs or crashes does not hold the gated tool call forever."
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Polianka.Session.Server.Gate

  setup do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    :ok
  end

  test "a checkpoint that answers returns its result" do
    assert Gate.bounded_checkpoint("s1", 1_000, fn "s1" -> :opened end) == :opened
  end

  test "a checkpoint that hangs is given up on after the cap" do
    log = capture_log(fn -> assert Gate.bounded_checkpoint("s2", 50, fn _ -> Process.sleep(:infinity) end) == nil end)
    assert log =~ "studio checkpoint gave up"
  end

  test "a checkpoint that crashes is given up on" do
    capture_log(fn -> assert Gate.bounded_checkpoint("s3", 1_000, fn _ -> exit(:boom) end) == nil end)
  end
end
