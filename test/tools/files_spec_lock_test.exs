defmodule Polianka.Tools.Files.SpecLockTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Files.SpecAnswer
  alias Polianka.Tools.Files.Store

  @moduletag :tmp_dir

  test "B110 on_spec_answered waits for the build.json lock held by another writer", %{tmp_dir: dir} do
    ctx = %{topic_dir: dir, topic: "t", repo: dir, cwd: dir, session_id: "s"}
    key = Store.build_file(ctx)
    me = self()

    holder =
      spawn_link(fn ->
        Store.locked(key, fn ->
          send(me, :held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :held

    ask = %{"id" => "a1", "gate" => %{"spec_path" => "dev/specs/x.md"}}
    task = Task.async(fn -> catch_error(SpecAnswer.on_spec_answered(ctx, ask, %{"option" => "reject"})) end)

    # the answer reads and writes build.json only while holding the lock
    assert Task.yield(task, 150) == nil
    send(holder, :release)
    assert Task.await(task)
  end
end
