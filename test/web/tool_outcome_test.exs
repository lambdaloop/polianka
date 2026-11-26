defmodule PoliankaWeb.ToolOutcomeTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.Notes

  test "pytest" do
    out =
      "FAILED tests/t.py::test_floor - assert 1\nFAILED tests/t.py::test_lags - KeyError\n==== 2 failed, 9 passed in 1.20s ===="

    assert Notes.tool_outcome("bash", out, true) == "2 failed: test_floor, test_lags"
    assert Notes.tool_outcome("bash", "===== 9 passed in 0.5s =====", false) == "9 passed"
  end

  test "cargo and ExUnit" do
    assert Notes.tool_outcome("bash", "test a::b ... FAILED\ntest result: FAILED. 7 passed; 1 failed; 0 ignored", true) ==
             "1 failed: a::b"

    assert Notes.tool_outcome("bash", "test result: ok. 7 passed; 0 failed;", false) == "7 passed"
    assert Notes.tool_outcome("bash", "Finished in 1s\n31 tests, 0 failures", false) == "31 passed"
    assert Notes.tool_outcome("ipython", "....\nResult: 21 passed\n", false) == "21 passed"
  end

  test "bsub, git commit" do
    assert Notes.tool_outcome("bash", "Job <155306447> is submitted to queue <gpu_l4>.", false) ==
             "job 155306447 on gpu_l4"

    assert Notes.tool_outcome(
             "bash",
             "[main 4fceced] fix it\n 3 files changed, 210 insertions(+), 4 deletions(-)",
             false
           ) == "4fceced, 3 files +210/−4"
  end

  test "failures: last error line verbatim, clipped at 80" do
    tb = "Traceback (most recent call last):\n  File \"x.py\", line 3\nKeyError: 'head_turn_rate'\n"
    assert Notes.tool_outcome("python", tb, true) == "✕ KeyError: 'head_turn_rate'"
    long = "error: " <> String.duplicate("word ", 40)
    o = Notes.tool_outcome("bash", long, true)
    assert String.starts_with?(o, "✕ error: word") and String.ends_with?(o, "…") and String.length(o) <= 80
  end

  test "hub tools give their own line; unknown tools give nothing" do
    assert Notes.tool_outcome("hub_status", ~s({"details":{},"text":"hub_status: queued as 01M"}), false) ==
             "hub_status: queued as 01M"

    assert Notes.tool_outcome("read", "lots of file text\nmore", false) == nil
    assert Notes.tool_outcome("bash", "", false) == nil
  end
end
