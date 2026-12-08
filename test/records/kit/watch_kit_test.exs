defmodule Polianka.Records.Kit.WatchKitTest do
  # spec c13, c14 §3 item 2: the watch reconciler passes the shared reconciler kit
  use ExUnit.Case, async: false
  use ExUnitProperties

  import Polianka.Records.ReconcilerKit.Property

  alias Polianka.Records.Store
  alias Polianka.Watches
  alias Polianka.Watches.Records

  @topic "t1"
  @moduletag timeout: 600_000

  defp hub(store) do
    # one atom per kit run, test-only
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"wk_#{System.unique_integer([:positive])}"

    cfg = %{
      emit: fn _, _, _, _ -> :ok end,
      wake: fn _o, _text, _d, _mode -> :delivered end,
      batch_ms: 20,
      min_every: 1,
      topic: @topic,
      records_store: store,
      # the tool call does not wait for the arm: the kit holds passes on purpose
      records_wait_ms: 50,
      run: fn _cmd, _cwd, _t, _env -> %{exit: 0, stdout: "RUNNING", stderr: "", ms: 1, error: false} end
    }

    start_supervised!(Supervisor.child_spec({Watches, name: name, cfg: cfg}, id: name))
    name
  end

  defp h, do: Process.get(:kit_hub)

  defp adapter do
    %{
      reconciler: Polianka.Watches.Reconciler,
      kinds: ["watch"],
      owner: Records.owner(@topic),
      writer: "session:s1",
      setup: fn store ->
        name = hub(store)
        Process.put(:kit_hub, name)
        Process.put(:kit_ids, %{})
        %{store: store, hub_for: fn @topic -> name end}
      end,
      teardown: fn _ -> stop_supervised(h()) end,
      write: &write/3,
      end: fn _ctx, {"watch", id} -> assert :ok = Watches.unregister(h(), id, "kit end", "s1") end,
      check: &holds/1,
      effects: fn _ -> h() |> Watches.list() |> Enum.map(&{&1["id"], &1["spec"]["every"]}) |> Enum.sort() end
    }
  end

  defp write(ctx, slot, n) do
    case Process.get(:kit_ids)[slot] do
      nil ->
        spec = %{name: "job#{slot}", check: "squeue", done_when: %{regex: "DONE"}, wake: "check", every: n + 1}
        # a pass that crashed answers the tool with an error although the runner retries it (reported)
        _ = Watches.register(h(), spec, %{owner: "s1", node: "s1"})

        [id] =
          for w <- Store.list(ctx.store, kind: "watch", half: "wanted"),
              w.data["spec"]["name"] == "job#{slot}",
              do: w.id

        Process.put(:kit_ids, Map.put(Process.get(:kit_ids), slot, id))
        {"watch", id}

      id ->
        assert :ok = Watches.edit(h(), id, %{every: n + 1}, "s1")
        {"watch", id}
    end
  end

  defp holds(ctx) do
    keys = ctx.keys
    live = Map.new(Watches.list(h()), &{&1["id"], &1})

    for {"watch", id} <- keys do
      w = Store.get(ctx.store, "watch", id, "wanted")
      seen = Store.get(ctx.store, "watch", id, "seen")

      if w.state == "ending" do
        assert seen.state == "gone", "#{id} ended but seen #{seen.state}"
        refute live[id], "#{id} ended but still armed on the hub"
      else
        assert seen.state == "ok", "#{id} seen #{seen.state} (#{seen.reason})"
        assert live[id], "#{id} wanted but not armed on the hub"
        assert live[id]["spec"]["every"] == w.data["spec"]["every"], "#{id} armed with a stale spec"
      end
    end

    ids = MapSet.new(keys, &elem(&1, 1))
    assert Enum.reject(Map.keys(live), &MapSet.member?(ids, &1)) == [], "a hub watch without a record"
    names = Enum.map(live, fn {_, w} -> w["name"] end)
    assert names == Enum.uniq(names), "a watch armed twice: #{inspect(names)}"
  end

  property("watches pass the reconciler kit", do: check_reconciler(adapter()))
end
