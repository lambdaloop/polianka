defmodule Polianka.Watches.GatesTest do
  # spec c11 gates: issue regressions (motobs 11-25, tailcycle 12-04) and the runtime monitors.
  use ExUnit.Case, async: true

  alias Polianka.Records.{ReconcilerKit, Store}
  alias Polianka.Watches.{Core, Monitor, Scan, Step}

  defp r(out), do: %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}
  defp watch(spec), do: Core.new_watch(spec, %{owner: "o", node: "o"}, 0, id: "w_1")
  defp last({_w, fx}), do: List.last(fx)

  setup do
    dir = Path.join(System.tmp_dir!(), "wg_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  describe "issue regressions" do
    test "motobs 11-25: a traceback 2KB above the LSF success summary, wrapper exit 0, is failed", %{dir: dir} do
      log = Path.join(dir, "train.log")
      tb = "Traceback (most recent call last):\n  File \"train.py\", line 88, in <module>\nRuntimeError: boom\n"
      filler = String.duplicate("epoch 3 step 100 loss 0.41\n", 80)
      summary = "------\nSuccessfully completed.\nResource usage summary:\n    CPU time : 1.0 sec.\n"
      File.write!(log, tb <> filler <> summary <> "finished\n")
      assert byte_size(filler) > 2_000

      s = Core.normalize(%{name: "train", kind: "training_run", jobs: [42], log: log, wake: "check the run"})
      {lines, _} = Scan.lines(s["outputs"], [dir], dir, s["markers"], %{})
      out = Enum.join(["jobs 1/1 finished: active=0 done=1 exit=0 lost=0" | lines], "\n")

      assert {:end, "failed", _, why} = last(Step.run(watch(s), %{result: r(out)}, 1_000))
      assert why =~ "marker"
    end

    test "tailcycle 12-04: a lost job is failed, and a job that never finishes expires", %{dir: _} do
      s = Core.normalize(%{name: "j", kind: "lsf_job", jobs: [9], wake: "w"})
      lost = "jobs 1/1 finished: active=0 done=0 exit=0 lost=1"
      assert {:end, "failed", _, _} = last(Step.run(watch(s), %{result: r(lost)}, 1_000))

      hung = "jobs 1/1 finished: active=1 done=0 exit=0 lost=0"
      assert {_w, fx} = Step.run(watch(s), %{result: r(hung)}, 1_000)
      refute Enum.any?(fx, &match?({:end, _, _, _}, &1))
      t = s["max_runtime"] * 1_000 + 1
      assert {:end, "expired", _, _} = last(Step.run(watch(s), %{result: r(hung)}, t))
    end
  end

  describe "monitors" do
    setup do
      {:ok, db} = Exqlite.Sqlite3.open(":memory:")
      Polianka.Records.Sql.create!(db)
      %{store: {:conn, db}}
    end

    defp want(store, id, deadline) do
      {:ok, _} =
        Store.want(store, "session:s1", "watch", id,
          topic: "t1",
          owner: "node:t1",
          data: %{"spec" => %{"name" => id}},
          deadline_ms: deadline
        )
    end

    defp see(store, id, state, data),
      do: {:ok, _} = Store.see(store, "node:t1", "watch", id, seen_version: 1, state: state, reason: state, data: data)

    test "an empty store and clean ends hold both properties", %{store: store} do
      assert Monitor.no_false_done(store) == []
      assert Monitor.watch_resolves(store, 10_000) == []

      want(store, "a", 100)
      clean = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\noutput /l: markers=0"
      see(store, "a", "done", %{"ended" => true, "typed" => "job", "out" => clean, "outputs" => 1})
      want(store, "b", 100)
      see(store, "b", "failed", %{"ended" => true, "typed" => "job", "out" => clean <> "\noutput /m: markers=2"})

      assert Monitor.no_false_done(store) == []
      assert Monitor.watch_resolves(store, 10_000) == []
    end

    test "they report a done not backed by its check and a watch past its deadline", %{store: store} do
      want(store, "a", nil)
      bad = "jobs 1/1 finished: active=0 done=1 exit=0 lost=0\noutput /l: markers=2"
      see(store, "a", "done", %{"ended" => true, "typed" => "job", "out" => bad, "outputs" => 1})
      want(store, "b", 100)
      see(store, "b", "ok", %{"armed" => true})
      want(store, "c", 100)

      assert [%{id: "a"}] = Monitor.no_false_done(store)
      assert ["b", "c"] = store |> Monitor.watch_resolves(10_000) |> Enum.map(& &1.id) |> Enum.sort()
      assert Monitor.watch_resolves(store, 50) == []
    end

    test "the event store variant works the same" do
      store = ReconcilerKit.start_store(:event_store)
      assert Monitor.no_false_done(store) == [] and Monitor.watch_resolves(store, 0) == []
    end
  end
end
