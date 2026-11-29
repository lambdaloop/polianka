defmodule Polianka.Tools.FilesTasksUnreadableTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Files
  alias Polianka.Tools.Files.Store
  alias Polianka.Tools.Files.Tasks

  @fixtures Path.expand("files", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "files_tasks_unreadable_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    me = self()

    ctx = %{
      session_id: "s1",
      topic: "t1",
      repo: dir,
      cwd: dir,
      emit: fn type, node, payload, take -> send(me, {:ev, type, node, payload, take}) end,
      new_id: fn -> "id#{System.unique_integer([:positive])}" end,
      now: fn -> "2026-11-22T00:00:00Z" end
    }

    {:ok, ctx: ctx, dir: dir}
  end

  test "B174: an unreadable tasks file is refused, not replaced", %{ctx: ctx, dir: dir} do
    rel = "dev/specs/widget.md"
    File.mkdir_p!(Path.dirname(Path.join(dir, rel)))
    File.write!(Path.join(dir, rel), File.read!(Path.join(@fixtures, "good_spec.md")))
    {:ok, _} = Files.call(ctx, "hub_spec", %{"op" => "submit", "path" => rel})
    assert_receive {:ev, "ask.created", _, ask, _}
    Files.on_spec_answered(ctx, ask, %{"actor" => "human", "option" => "approve"})

    f = Store.tasks_file(ctx)
    File.mkdir_p!(Path.dirname(f))
    File.write!(f, "{ this is not json")

    res =
      Files.register_tasks(ctx, %{spec_path: rel, node: "s1", tasks: [%{"title" => "t", "owns" => ["lib/widget.ex"]}]})

    assert res["ok"] == false
    assert hd(res["errors"]) =~ "cannot be read"
    assert File.read!(f) == "{ this is not json"
  end

  test "B111: git output that is an error is not read as file names" do
    assert Tasks.names(%{code: 0, stdout: "lib/a.ex\nlib/b.ex\n"}) == ["lib/a.ex", "lib/b.ex", ""]
    assert Tasks.names(%{code: 128, stdout: "fatal: bad revision 'x'\n"}) == []
  end
end
