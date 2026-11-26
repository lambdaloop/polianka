defmodule Polianka.Projection.CommandsTest do
  use ExUnit.Case, async: true
  alias Polianka.Projection

  defp ev(type, p),
    do: %{
      "id" => "e-#{type}-#{:erlang.unique_integer([:positive])}",
      "topic" => "t",
      "seq" => 1,
      "type" => type,
      "class" => "control",
      "origin" => "core",
      "ts" => "2026-11-25T00:00:00Z",
      "payload" => p
    }

  defp state(st), do: Projection.rows(st, "commands") |> hd() |> Map.get("state")

  defp created,
    do: Projection.apply(Projection.new(), ev("command.created", %{"cmd_id" => "c1", "op" => "rpc", "target" => "s1"}))

  test "jcode user input with cmd_id marks injected" do
    st = Projection.apply(created(), ev("input.received", %{"node" => "s1", "kind" => "user", "cmd_id" => "c1"}))
    assert state(st) == "injected"
  end

  test "any order of late progress events never undoes injected" do
    late = [
      ev("command.result", %{"cmd_id" => "c1", "state" => "queued"}),
      ev("command.result", %{"cmd_id" => "c1", "state" => "restarting"}),
      ev("command.result", %{"cmd_id" => "c1", "state" => "starting"}),
      ev("command.result", %{"cmd_id" => "c1", "state" => "held"})
    ]

    inj = ev("input.received", %{"node" => "s1", "kind" => "user", "cmd_id" => "c1"})

    for _ <- 1..50 do
      evs = Enum.shuffle([inj | late])
      st = Enum.reduce(evs, created(), &Projection.apply(&2, &1))
      assert state(st) == "injected"
    end
  end

  test "terminal result wins over delivered, unknown ids are ignored" do
    st = Projection.apply(created(), ev("input.delivered", %{"node" => "s1", "cmd_id" => "c1"}))
    st = Projection.apply(st, ev("command.result", %{"cmd_id" => "c1", "state" => "failed", "reason" => "x"}))
    st = Projection.apply(st, ev("input.delivered", %{"node" => "s1", "cmd_id" => "nope"}))
    assert [%{"state" => "failed", "reason" => "x"}] = Projection.rows(st, "commands")
  end
end
