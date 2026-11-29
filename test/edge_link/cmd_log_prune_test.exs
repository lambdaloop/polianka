defmodule Polianka.EdgeLink.CmdLogPruneTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.CmdLog

  @day 24 * 3_600_000

  defp rec(id, status, at), do: %{"id" => id, "edge" => "e1", "status" => status, "acked_at" => at}

  test "B089: prune drops finished commands older than a day and never a pending one" do
    now = 10 * @day

    acc = %{
      "old" => rec("old", "ok", now - @day - 1),
      "fresh" => rec("fresh", "ok", now - 1_000),
      "pending" => Map.delete(rec("pending", "pending", nil), "acked_at"),
      "pending_old" => rec("pending_old", "pending", 1)
    }

    assert acc |> CmdLog.prune(now) |> Map.keys() |> Enum.sort() == ["fresh", "pending", "pending_old"]
  end

  test "B089: a replayed result is aged by its event time, so an old result is pruned on load" do
    created = %{"type" => "command.created", "payload" => %{"id" => "c1", "edge" => "e1", "status" => "pending"}}

    result = %{
      "type" => "command.result",
      "ts" => "2020-01-01T00:00:00Z",
      "payload" => %{"cmd_id" => "c1", "status" => "ok", "result" => nil}
    }

    folded = %{} |> CmdLog.fold(created) |> CmdLog.fold(result)
    assert %{"c1" => %{"status" => "ok", "acked_at" => at}} = folded
    assert at == 1_577_836_800_000
    assert CmdLog.prune(folded) == %{}
  end
end
