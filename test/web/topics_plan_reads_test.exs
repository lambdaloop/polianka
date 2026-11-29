defmodule PoliankaWeb.Read.TopicsPlanReadsTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.Read.Topics

  test "B147: idle topics with a fresh summary are not started and cold starts are capped" do
    tids = ~w(run1 run2 old1 old2 new1 new2 new3 new4)
    running? = &(&1 in ["run1", "run2"])
    fresh? = &(&1 in ["old1", "old2"])

    plan = Topics.plan_reads(tids, running?, fresh?, 2)
    assert plan.read == ["run1", "run2", "new1", "new2"]
    assert plan.reuse == ["old1", "old2"]
    assert plan.wait == ["new3", "new4"]
  end

  test "B147: a cap of zero starts nothing cold" do
    plan = Topics.plan_reads(~w(a b), fn _ -> false end, fn _ -> false end, 0)
    assert plan == %{read: [], reuse: [], wait: ["a", "b"]}
  end
end
