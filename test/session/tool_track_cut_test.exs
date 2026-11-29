defmodule Polianka.Session.ToolTrackCutTest do
  use ExUnit.Case, async: true

  alias Polianka.Session.Server.ToolTrack

  test "B199: an input cut at the cap is replaced by tool_exec's assembled input so written paths are found" do
    patch = "*** Begin Patch\n*** Update File: lib/a.ex\n" <> String.duplicate("+x\n", 40_000) <> "*** End Patch"
    d = %{tool_in: %{}}
    d = ToolTrack.note_tool(d, %{"ev" => "tool_start", "call_id" => "c1", "name" => "apply_patch"})

    json = JSON.encode!(%{"patch_text" => patch})

    d =
      json
      |> String.codepoints()
      |> Enum.chunk_every(4_000)
      |> Enum.reduce(d, fn chunk, d ->
        ToolTrack.note_tool(d, %{"ev" => "tool_input_delta", "call_id" => "c1", "delta" => Enum.join(chunk)})
      end)

    d = ToolTrack.note_tool(d, %{"ev" => "tool_exec", "call_id" => "c1", "input" => %{"patch_text" => patch}})
    ev = ToolTrack.put_tool(%{"name" => "apply_patch"}, d.tool_in["c1"])
    assert ToolTrack.written_paths(ev) == ["lib/a.ex"]
  end
end
