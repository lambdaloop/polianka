defmodule Polianka.Broker.GrantsRestoreTest do
  @moduledoc "Step 31 item 3: Grants.restore decides empty-vs-live under the projection lock."
  use ExUnit.Case, async: false
  alias Polianka.Broker.Grants

  setup ctx do
    dir = Path.join(System.tmp_dir!(), "pe-gr-#{System.os_time(:nanosecond)}-#{:rand.uniform(1_000_000)}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    Map.put(ctx, :dir, dir)
  end

  test "restore decides empty-vs-live under the lock, so a grant recorded meanwhile survives", ctx do
    path = Path.join(ctx.dir, "broker_grants.json")
    me = self()

    # hold the projection lock; the restore starts (and, with the old code, reads an empty cache
    # outside the lock), then a grant only this edge knows is recorded under the lock
    holder =
      spawn_link(fn ->
        :global.trans({{Grants, path}, self()}, fn ->
          send(me, :locked)

          receive do
            :go -> :ok
          end

          Grants.record(path, %{"op" => "created", "grant" => "mine", "class" => "jobs", "scope" => %{"topic" => "ta"}})
        end)

        send(me, :released)
      end)

    assert_receive :locked
    task = Task.async(fn -> Grants.restore([%{"id" => "core1", "state" => "open", "topic" => "ta"}], path) end)
    # restore waits for the lock instead of racing the writer that holds it
    refute Task.yield(task, 300)
    send(holder, :go)
    assert_receive :released
    result = Task.await(task)

    assert result["mine"]["state"] == "open"
    assert result["core1"]["state"] == "open"
    assert Grants.load(path)["mine"]["state"] == "open"
  end
end
