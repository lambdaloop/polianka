defmodule Polianka.Records.RunnerTest do
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Runner, Store}

  @k "session_settings"

  setup do
    {:ok, store: start_store(:event_store)}
  end

  defp want(store, id, data, owner \\ "node:t1"),
    do: {:ok, _} = Store.want(store, "lili", @k, id, topic: "t1", owner: owner, data: data)

  test "a change is applied and seen catches up, version by version", %{store: s} do
    %{fake: fake} = start_runner(s)
    want(s, "s1", %{"model" => "a"})
    assert %{state: "ok", reason: "applied v1"} = await_seen(s, @k, "s1", 1)
    want(s, "s1", %{"model" => "b"})
    assert %{state: "ok", seen_version: 2} = await_seen(s, @k, "s1", 2)
    assert Store.caught_up?(Store.pair(s, @k, "s1"))
    assert world(fake) == %{{@k, "s1"} => %{"model" => "b"}}
  end

  test "records owned by someone else are left alone", %{store: s} do
    %{runner: r} = start_runner(s)
    want(s, "other", %{"x" => 1}, "node:t2")
    want(s, "mine", %{"x" => 1})
    await_seen(s, @k, "mine", 1)
    :ok = Runner.pull(r)
    assert Store.get(s, @k, "other", "seen") == nil
  end

  test "a lost hint is repaired by the timer pull", %{store: s} do
    start_runner(s, hint_filter: drop_hints(:all), pull_ms: 50)
    want(s, "s1", %{"model" => "a"})
    assert %{state: "ok"} = await_seen(s, @k, "s1", 1)
  end

  test "without hints or timer nothing happens until a pull", %{store: s} do
    %{runner: r} = start_runner(s, hint_filter: drop_hints(:all), pull_ms: :infinity)
    # the startup pull is queued in init: let it run before the want, else under load it picks the record up
    _ = Runner.info(r)
    want(s, "s1", %{"model" => "a"})
    Process.sleep(50)
    assert Store.get(s, @k, "s1", "seen") == nil
    :ok = Runner.pull(r)
    await_seen(s, @k, "s1", 1)
  end

  test "repeated crashes quarantine one key with the reason, others keep running", %{store: s} do
    %{fake: fake} = start_runner(s, max_crashes: 3)
    crash(fake, {@k, "bad"}, 3)
    want(s, "bad", %{"x" => 1})
    want(s, "good", %{"x" => 1})
    assert %{state: "ok"} = await_seen(s, @k, "good", 1)

    seen = await_seen(s, @k, "bad", 1)
    assert seen.state == "quarantined"
    assert seen.reason =~ "quarantined after 3 crashes"
    assert seen.reason =~ "injected crash"

    # a new wanted version lifts the quarantine
    want(s, "bad", %{"x" => 2})
    assert %{state: "ok", reason: "applied v2"} = await_seen(s, @k, "bad", 2)
  end

  test "a crash writes seen error at the previous version, then the retry succeeds", %{store: s} do
    %{fake: fake} = start_runner(s, max_crashes: 5, retry_ms: 200)
    crash(fake, {@k, "s1"}, 1)
    want(s, "s1", %{"x" => 1})

    wait_until(fn -> match?(%{state: "error"}, Store.get(s, @k, "s1", "seen")) end)
    err = Store.get(s, @k, "s1", "seen")

    assert err.seen_version == 0
    assert err.reason =~ "crashed (1/5)"
    assert %{state: "ok"} = await_seen(s, @k, "s1", 1)
  end

  test "a newer version arriving mid-run reruns after, never concurrently", %{store: s} do
    %{runner: r, fake: fake} = start_runner(s)
    slow(fake, {@k, "s1"}, 150)
    want(s, "s1", %{"v" => 1})
    wait_until(fn -> {@k, "s1"} in Runner.info(r).running end)
    want(s, "s1", %{"v" => 2})
    want(s, "s1", %{"v" => 3})
    assert %{seen_version: 3, state: "ok"} = await_seen(s, @k, "s1", 3)
    # v2 and v3 may be pulled together (one rerun) or apart, but never run concurrently or out of order
    calls = calls(fake, {@k, "s1"})
    assert hd(calls) == 1 and List.last(calls) == 3 and calls == Enum.uniq(Enum.sort(calls))
    assert overlaps(fake) == []
  end

  test "changed keys run before the periodic sweep", %{store: s} do
    for i <- 1..5, do: want(s, "old#{i}", %{"i" => i})
    %{runner: r, fake: fake} = start_runner(s, max_concurrency: 1, hint_filter: drop_hints(:all))
    # the start pull handles the old keys; the world is then wiped so the sweep has work again
    for i <- 1..5, do: await_seen(s, @k, "old#{i}", 1)
    Agent.update(fake, &%{&1 | world: %{}, calls: []})
    for i <- 1..5, do: slow(fake, {@k, "old#{i}"}, 200)
    :ok = Runner.sweep(r)
    want(s, "new", %{"n" => 1})
    :ok = Runner.pull(r)
    wait_until(fn -> length(Agent.get(fake, & &1.calls)) == 6 end)
    order = fake |> Agent.get(& &1.calls) |> Enum.reverse() |> Enum.map(fn {{_, id}, _} -> id end)
    # one sweep key was already running when "new" arrived; "new" jumps the rest of the sweep
    assert Enum.at(order, 1) == "new"
  end

  @tag :tmp_dir
  test "the sweep uses keys/1 of a reconciler module that is not loaded yet", %{store: s, tmp_dir: dir} do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    mod = :"Elixir.Polianka.Records.RunnerTest.Unloaded#{System.unique_integer([:positive])}"

    [{^mod, beam}] =
      Code.compile_string("""
      defmodule #{inspect(mod)} do
        def keys(%{pid: pid}), do: send(pid, :keys_called) && []
        def fetch(_key, _st), do: {:ok, nil}
        def reconcile(_item, _actual, _st), do: :ok
        def finish(_item, _result, _ctx), do: {:ok, nil}
      end
      """)

    # on the code path as a beam file, but not loaded: what a release's lazy loading gives a fresh runner
    File.write!(Path.join(dir, "#{mod}.beam"), beam)
    :code.purge(mod)
    :code.delete(mod)
    true = Code.prepend_path(dir)
    on_exit(fn -> Code.delete_path(dir) end)
    refute :erlang.module_loaded(mod)

    %{runner: r} = start_runner(s, reconciler: mod, state: %{pid: self()})
    :ok = Runner.sweep(r)
    assert_receive :keys_called, 2_000
  end

  test "the cursor is saved in the store and resumed after a restart", %{store: s} do
    fake = new_fake()
    %{runner: r} = start_runner(s, fake: fake, id: :r1)
    want(s, "s1", %{"x" => 1})
    await_seen(s, @k, "s1", 1)
    :ok = Runner.pull(r)
    %{cursor: cursor} = Runner.info(r)
    assert cursor > 0
    assert Store.cursor(s, "runner:node:t1:message,session_settings", Store.store_id(s)) == cursor
    stop_supervised!(:r1)

    want(s, "s2", %{"x" => 2})
    start_runner(s, fake: fake, id: :r2)
    await_seen(s, @k, "s2", 1)
    assert calls(fake, {@k, "s1"}) == [1]
    assert calls(fake, {@k, "s2"}) == [1]
  end

  test "requests are advanced to done or failed with a reason", %{store: s} do
    start_runner(s)
    {:ok, _} = Store.request(s, "lili", "message", "m1", topic: "t1", owner: "node:t1", data: %{"text" => "hi"})
    {:ok, _} = Store.request(s, "lili", "message", "m2", topic: "t1", owner: "node:t1", data: %{"fail" => "no route"})
    assert %{state: "done", reason: "delivered"} = await_request_state(s, "message", "m1", "done")
    assert %{state: "failed", reason: "no route"} = await_request_state(s, "message", "m2", "failed")
  end

  test "a request that keeps crashing is failed with the reason", %{store: s} do
    %{fake: fake} = start_runner(s, max_crashes: 2)
    crash(fake, {"message", "m1"}, 5)
    {:ok, _} = Store.request(s, "lili", "message", "m1", topic: "t1", owner: "node:t1", data: %{})
    r = await_request_state(s, "message", "m1", "failed")
    assert r.reason =~ "quarantined after 2 crashes"
  end

  test "an ending record is cleaned up and answered gone", %{store: s} do
    %{fake: fake} = start_runner(s)
    want(s, "s1", %{"x" => 1})
    await_seen(s, @k, "s1", 1)
    {:ok, _} = Store.finish(s, "lili", @k, "s1", "session closed")
    assert %{state: "gone", seen_version: 2} = await_seen(s, @k, "s1", 2)
    assert world(fake) == %{}
  end

  test "the in-memory conn store works for a single writer", _ do
    s = start_store()
    %{runner: r} = start_runner(s, hint_filter: drop_hints(:all))
    want(s, "s1", %{"x" => 1})
    :ok = Runner.pull(r)
    assert %{state: "ok"} = await_seen(s, @k, "s1", 1)
  end

  defp wait_until(fun, timeout \\ 10_000), do: wait_until(fun, System.monotonic_time(:millisecond) + timeout, :go)

  defp wait_until(fun, deadline, :go) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("condition never became true")

      true ->
        Process.sleep(5)
        wait_until(fun, deadline, :go)
    end
  end
end
