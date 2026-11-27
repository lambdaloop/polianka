defmodule Polianka.ProjectRootsLockTest do
  @moduledoc "`ProjectRoots.record/3` takes a lock that excludes other processes (the requester id is the process, not the file)."
  use ExUnit.Case, async: false
  alias Polianka.ProjectRoots

  test "a record waits while another process holds the file's lock, then both writes survive" do
    file = Path.join(System.tmp_dir!(), "pe-roots-lock-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> Polianka.Persist.delete(:project_roots, file) end)
    me = self()

    holder =
      spawn_link(fn ->
        :global.trans({{ProjectRoots, file}, self()}, fn ->
          send(me, :locked)

          receive do
            :go -> ProjectRoots.record("held", ["/h"], file)
          end
        end)

        send(me, :released)
      end)

    assert_receive :locked, 2_000
    task = Task.async(fn -> ProjectRoots.record("late", ["/l"], file) end)
    assert Task.yield(task, 300) == nil, "the record ran while the lock was held"
    send(holder, :go)
    assert_receive :released, 2_000
    assert %{"held" => _, "late" => _} = Task.await(task, 2_000)
  end
end
