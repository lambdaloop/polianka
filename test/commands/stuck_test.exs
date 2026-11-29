defmodule Polianka.Commands.StuckTest do
  use ExUnit.Case, async: false
  alias Polianka.{Commands.Stuck, Projection}

  defp ev(type, p, ts), do: %{"type" => type, "topic" => "t1", "ts" => ts, "payload" => p}

  test "non-terminal commands older than 5 min are counted by state, terminal ones are not" do
    old = "2026-01-01T00:00:00Z"

    proj =
      Enum.reduce(
        [
          ev("command.created", %{"cmd_id" => "a", "op" => "rpc", "target" => "s1"}, old),
          ev("command.created", %{"cmd_id" => "b", "op" => "rpc", "target" => "s1"}, old),
          ev("command.result", %{"cmd_id" => "b", "state" => "done"}, old),
          ev("command.created", %{"cmd_id" => "c", "op" => "rpc", "target" => "s1"}, "2026-01-01T00:09:00Z")
        ],
        Projection.new(),
        fn e, st -> Projection.apply(st, e) end
      )

    now = DateTime.to_unix(~U[2026-01-01 00:10:00Z], :millisecond)
    assert %{"queued" => 1} = Stuck.summarize(proj, now)
  end

  test "B227: a command with an unreadable created_at is not counted as stuck" do
    proj =
      Enum.reduce(
        [ev("command.created", %{"cmd_id" => "a", "op" => "rpc", "target" => "s1"}, "not a time")],
        Projection.new(),
        fn e, st -> Projection.apply(st, e) end
      )

    assert Stuck.summarize(proj, DateTime.to_unix(~U[2026-01-01 00:10:00Z], :millisecond)) == %{}
  end

  test "note/2 feeds the report, warnings and telemetry" do
    me = self()
    :telemetry.attach("stuck-test", [:polianka, :commands, :stuck], fn _, m, md, _ -> send(me, {:tel, m, md}) end, nil)
    Stuck.note("tstuck", %{"accepted" => 2})
    assert_receive {:tel, %{count: 2}, %{topic: "tstuck"}}
    assert %{"accepted" => 2} = Stuck.report()["tstuck"]
    assert Enum.any?(Stuck.warnings(), &(&1.topic == "tstuck"))
    Stuck.note("tstuck", %{})
    refute Map.has_key?(Stuck.report(), "tstuck")
    :telemetry.detach("stuck-test")
  end
end
