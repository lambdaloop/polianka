defmodule Polianka.Commands.TickTest do
  use ExUnit.Case, async: false

  alias Polianka.Commands.Tick

  defp st, do: %{topic: "tick-t1", proj: Polianka.Projection.new(), commands: %{"c9" => %{"status" => "ok"}}}

  test "a tick writes no commands log, even for a final command" do
    dir = Path.join(System.tmp_dir!(), "pe_tick_#{System.unique_integer([:positive])}")
    Application.put_env(:polianka, :parity_dir, dir)
    on_exit(fn -> Application.delete_env(:polianka, :parity_dir) end)
    assert :ok = Tick.tick(st())
    refute File.exists?(Path.join(dir, "commands.jsonl"))
  end

  test "a tick that raises is logged and counted, never raised" do
    before = Polianka.Counters.count("command_tick")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Tick.tick(%{topic: "tick-t1", proj: nil, commands: %{}})
      end)

    assert log =~ "command tick failed for \"tick-t1\""
    assert Polianka.Counters.count("command_tick") == before + 1
  end

  test "arm sends one :command_tick until it fires" do
    Polianka.Config.put_test(:command_tick_ms, 30)
    on_exit(fn -> Polianka.Config.put_test(:command_tick_ms, 10_000) end)
    assert :ok = Tick.arm()
    assert :ok = Tick.arm()
    assert_receive :command_tick, 1000
    refute_receive :command_tick, 50
  end
end
