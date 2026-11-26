defmodule Polianka.Watches.NudgeTest do
  use ExUnit.Case, async: true
  alias Polianka.Watches.Nudge

  @i %{
    "id" => "i1",
    "node" => "s1",
    "action" => "compute_submit",
    "began_at" => 2000,
    "details" => %{"job_id" => "4242"}
  }

  test "nudges an unwatched job started this run, once" do
    t = Nudge.text([@i], [], "s1", 1000)
    assert t =~ "You started a cluster job (intent i1) this turn but registered no watch"
    assert Nudge.text([@i], [], "s1", 1000, true) == nil
  end

  test "no nudge when watched, older, other node or harmless" do
    assert Nudge.text([@i], [%{"intent" => "i1"}], "s1", 1000) == nil
    assert Nudge.text([@i], [%{"spec" => %{"check" => "squeue -j 4242"}}], "s1", 1000) == nil
    assert Nudge.text([@i], [], "s1", 3000) == nil
    assert Nudge.text([@i], [], "s2", 1000) == nil
    assert Nudge.text([%{@i | "action" => "read"}], [], "s1", 1000) == nil
    assert Nudge.text([%{@i | "action" => "download"}], [], "s1", 1000) =~ "a download"
  end
end
