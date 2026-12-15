defmodule Polianka.Topic.AnswerSweepTest do
  # The answer sweep flags an answer that waits past the stall mark, once,
  # and never flags anything else.
  use ExUnit.Case, async: false

  alias Polianka.Topic.AnswerSweep

  @now 1_000_000_000_000

  setup do
    Application.delete_env(:polianka, :answer_stall_ms)
    on_exit(fn -> Application.delete_env(:polianka, :answer_stall_ms) end)
    :ok
  end

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp cmd(id, op, status, sent_ms_ago, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "op" => op,
        "status" => status,
        "sent_at" => iso(@now - sent_ms_ago),
        "args" => %{"ask" => "a_" <> id}
      },
      extra
    )
  end

  defp flagged(list), do: AnswerSweep.stalled(Map.new(list, &{&1["id"], &1}), @now) |> Enum.map(&elem(&1, 0)["id"])

  test "a sent answer waiting past the stall mark is flagged, a young one is not" do
    assert flagged([cmd("old", "answer_ask", "sent", 11 * 60_000), cmd("young", "answer_ask", "sent", 5_000)]) == [
             "old"
           ]
  end

  test "an answer that is done, already flagged, or not an answer is never flagged" do
    assert flagged([
             cmd("ok", "answer_ask", "ok", 11 * 60_000),
             cmd("dead", "answer_ask", "dead", 11 * 60_000),
             cmd("flagged", "answer_ask", "sent", 11 * 60_000, %{"stalled" => true}),
             cmd("rpc", "rpc", "sent", 11 * 60_000)
           ]) == []
  end

  test "a queued answer waits since it was made" do
    queued = %{
      "id" => "q",
      "op" => "answer_ask",
      "status" => "queued",
      "created_at" => iso(@now - 11 * 60_000),
      "args" => %{}
    }

    assert flagged([queued]) == ["q"]
  end

  test "the stall mark is read from the app env" do
    Application.put_env(:polianka, :answer_stall_ms, 0)
    assert flagged([cmd("now", "answer_ask", "sent", 1_000)]) == ["now"]
  end

  describe "redrive_due" do
    defp due(list), do: AnswerSweep.redrive_due(Map.new(list, &{&1["id"], &1}), @now) |> Enum.map(&elem(&1, 0)["id"])

    test "a waiting answer past the stall mark is due, again only a stall interval after its last drive" do
      assert due([cmd("old", "answer_ask", "sent", 40_000), cmd("young", "answer_ask", "sent", 5_000)]) == ["old"]
      assert due([cmd("d", "answer_ask", "sent", 90_000, %{"redriven_ms" => @now - 20_000})]) == []
      assert due([cmd("d", "answer_ask", "sent", 90_000, %{"redriven_ms" => @now - 70_000})]) == ["d"]
    end

    test "it is due even when already flagged, and never for a settled answer or another op" do
      assert due([cmd("f", "answer_ask", "sent", 40_000, %{"stalled" => true})]) == ["f"]
      assert due([cmd("ok", "answer_ask", "ok", 40_000), cmd("rpc", "rpc", "sent", 40_000)]) == []
    end
  end
end
