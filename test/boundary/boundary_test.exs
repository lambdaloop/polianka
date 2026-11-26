defmodule Polianka.BoundaryTest do
  use ExUnit.Case, async: true

  alias Polianka.Boundary.{EdgeRun, Event, Health, Ledger, ToolArgs}

  # Fixtures are the shapes that crashed live (fixed in 659fbeb, 5ff453a, 41bb443): a map where text was
  # expected, a done_when item that is a map, and an edge client state from before a hot load.
  describe "Ledger" do
    test "text and why of a ledger entry read any shape without raising" do
      assert {:ok, "keep pages"} = Ledger.parse_text(%{"text" => "keep pages"})
      assert {:ok, "a; b"} = Ledger.parse_text(["a", "b"])
      assert {:ok, "3"} = Ledger.parse_why(3)
      assert {:ok, "keep pages"} = Ledger.parse_why(%{"text" => "keep pages"})
      assert {:ok, ""} = Ledger.parse_text(nil)
      assert {:ok, "a b"} = Ledger.parse_text("  a \n  b ")
      assert {:error, {:unreadable, :tuple}} = Ledger.parse_text({:t, 1})
      assert {:error, {:unreadable, :pid}} = Ledger.parse_why(self())
      assert {:ok, ""} = Ledger.parse_text(%{"x" => 1})
    end

    test "why keeps its line breaks, text collapses them" do
      assert {:ok, "a\nb"} = Ledger.parse_why("  a\nb \n")
      assert {:ok, "a b"} = Ledger.parse_text("a\nb")
    end

    test "takeaway is one line of at most 800 characters" do
      assert {:ok, s} = Ledger.parse_takeaway(String.duplicate("x ", 1000))
      assert String.length(s) <= 800
      assert {:ok, ""} = Ledger.parse_takeaway(nil)
    end

    test "done_when items read maps, pairs and bare values" do
      assert {:ok, %{"text" => "t", "state" => "open"}} = Ledger.parse_done_when("t")
      assert {:ok, %{"text" => "t", "state" => "done"}} = Ledger.parse_done_when(["t", true])
      assert {:ok, %{"text" => "t", "state" => "open"}} = Ledger.parse_done_when(["t"])

      assert {:ok, %{"text" => "t", "state" => "dropped", "need" => "land", "note" => "n"}} =
               Ledger.parse_done_when(%{"text" => "t", "state" => "dropped", "need" => "land", "note" => "n"})

      assert {:ok, %{"text" => "t", "state" => "done"}} = Ledger.parse_done_when(%{"text" => "t", "done" => true})
      assert {:ok, %{"text" => "12", "state" => "open"}} = Ledger.parse_done_when(12)
      assert {:error, _} = Ledger.parse_done_when({:a, :b})
    end
  end

  describe "EdgeRun" do
    test "an edge client state from before the hot load reads as today's map" do
      ref = make_ref()
      assert {:ok, %{}} == EdgeRun.parse_cmd_run(nil)
      assert {:ok, %{^ref => {"c1", _, :global}}} = EdgeRun.parse_cmd_run({"c1", self(), ref})
      run = %{ref => {"c1", self(), "node"}}
      assert {:ok, ^run} = EdgeRun.parse_cmd_run(run)
      assert {:error, _} = EdgeRun.parse_cmd_run(:running)
      assert {:error, _} = EdgeRun.parse_cmd_run(%{"x" => 1})
    end
  end

  describe "Event" do
    test "one bad row is dropped, the rest of the batch is read" do
      good = %{"type" => "x", "payload" => %{"a" => 1}}

      evs = [
        good,
        %{"type" => "y", "payload" => "not json"},
        :junk,
        %{type: "z"},
        %{"type" => "w", "payload" => ~s({"k":2})}
      ]

      assert [%Event{type: "x"}, %Event{type: "z", payload: %{}}, %Event{type: "w", payload: %{"k" => 2}}] =
               Event.parse_events(evs)

      assert [] = Event.parse_events(:nope)
      assert {:error, :bad_type} = Event.parse_event(%{"payload" => %{}})
    end
  end

  describe "ToolArgs" do
    test "args are a string-keyed map or an error" do
      assert {:ok, %{}} == ToolArgs.parse_tool_args(nil)
      assert {:ok, %{"a" => 1}} == ToolArgs.parse_tool_args(%{a: 1})
      assert {:ok, %{"a" => 1}} == ToolArgs.parse_tool_args(~s({"a":1}))
      assert {:error, "tool args must be an object"} == ToolArgs.parse_tool_args([1, 2])
      assert {:error, _} = ToolArgs.parse_tool_args("[1]")
      assert {:error, _} = ToolArgs.parse_tool_args("not json")
    end
  end

  describe "Health" do
    test "values a JSON encoder cannot take become text" do
      assert {:ok, h} = Health.parse_health(%{up: true, pid: self(), t: {1, 2}, n: %{k: :v}, l: [1, :a]})
      assert h["up"] == true
      assert h["pid"] =~ "#PID"
      assert h["t"] == "{1, 2}"
      assert h["n"] == %{"k" => "v"}
      assert h["l"] == [1, "a"]
      assert is_binary(JSON.encode!(h))
      assert {:error, :not_a_map} = Health.parse_health([1])
    end
  end
end
