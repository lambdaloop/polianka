defmodule Polianka.Session.SpecWriteHookTest do
  use ExUnit.Case, async: true
  alias Polianka.Session.Server

  test "R46: write/edit/apply_patch tool_done yields the written paths" do
    assert Server.written_paths(%{"name" => "write", "input" => %{"file_path" => "dev/specs/a.md"}}) == [
             "dev/specs/a.md"
           ]

    assert Server.written_paths(%{"name" => "edit", "input" => %{"path" => "x.ex"}}) == ["x.ex"]
    assert Server.written_paths(%{"name" => "edit", "input" => %{"path" => "x.ex"}, "error" => "no"}) == []
    assert Server.written_paths(%{"name" => "bash", "input" => %{"command" => "ls"}}) == []

    patch = "*** Begin Patch\n*** Update File: dev/specs/b.md\n@@\n-x\n+y\n*** Add File: lib/n.ex\n+z\n*** End Patch"

    assert Server.written_paths(%{"name" => "apply_patch", "input" => %{"patch_text" => patch}}) == [
             "dev/specs/b.md",
             "lib/n.ex"
           ]

    diff = "--- a/dev/specs/c.md\n+++ b/dev/specs/c.md\n@@\n-a\n+b\n"
    assert Server.written_paths(%{"name" => "apply_patch", "input" => diff}) == ["dev/specs/c.md"]
  end
end
