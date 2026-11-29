defmodule Polianka.Topic.CommandLogIdemTest do
  use ExUnit.Case, async: true

  alias Polianka.Topic.CommandLog

  defp cmd(status, idem, age_s) do
    at = DateTime.utc_now() |> DateTime.add(-age_s) |> DateTime.to_iso8601()
    %{"id" => "c1", "idem_key" => idem, "status" => status, "created_at" => at}
  end

  # a repeat that is not a duplicate falls through to creation, which without an edge answers :offline_node
  defp repeat(c) do
    st = %{commands: %{"c1" => c}, native: nil}
    CommandLog.command(st, op: "zz_no_such_op", idem_key: c["idem_key"])
  end

  test "a repeat while the command is in flight or just done is the same command" do
    assert {:reply, {:ok, %{"id" => "c1"}}, _} = repeat(cmd("sent", "k1", 1))
    assert {:reply, {:ok, %{"id" => "c1"}}, _} = repeat(cmd("ok", "ask:a:x", 5))
    assert {:reply, {:ok, %{"id" => "c1"}}, _} = repeat(cmd("ok", "other:key", 3600))
  end

  test "a failed command is retried, and an old answer is sent again after the ask was re-opened" do
    assert {:reply, {:error, :offline_node}, _} = repeat(cmd("failed", "k1", 1))
    assert {:reply, {:error, :offline_node}, _} = repeat(cmd("expired", "k1", 1))
    assert {:reply, {:error, :offline_node}, _} = repeat(cmd("ok", "ask:a:x", 120))
  end
end
