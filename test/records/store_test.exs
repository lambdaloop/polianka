defmodule Polianka.Records.StoreTest do
  use ExUnit.Case, async: true

  alias Polianka.EventStore
  alias Polianka.Records.{Record, Sql, Store}

  defp conn_store do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Sql.create!(db)
    {:conn, db}
  end

  defp es_store(ctx) do
    dir = Path.join(System.tmp_dir!(), "rec_store_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    name = :"rec_store_#{ctx.test |> :erlang.phash2()}_#{System.unique_integer([:positive])}"
    start_supervised!({EventStore, path: Path.join(dir, "core.db"), name: name, backups_dir: Path.join(dir, "b")})
    name
  end

  for backend <- [:conn, :event_store] do
    describe "#{backend}" do
      setup ctx do
        store = if unquote(backend) == :conn, do: conn_store(), else: es_store(ctx)
        %{store: store}
      end

      test "wanted version goes up by one, seen catches up", %{store: s} do
        assert {:ok, %Record{version: 1, owner: "node:t1"}} =
                 Store.want(s, "lili", "session_settings", "s1", topic: "t1", owner: "node:t1", data: %{"model" => "a"})

        assert {:ok, %Record{version: 2}} = Store.want(s, "hub", "session_settings", "s1", data: %{"model" => "b"})
        refute Store.caught_up?(Store.pair(s, "session_settings", "s1"))

        assert {:ok, %Record{seen_version: 2}} =
                 Store.see(s, "node:t1", "session_settings", "s1", seen_version: 2, reason: "applied")

        assert Store.caught_up?(Store.pair(s, "session_settings", "s1"))
      end

      test "rule 1: only deciders write wanted, only the owner writes seen", %{store: s} do
        assert {:error, {0, :not_decider}} =
                 Store.want(s, "node:t1", "session_settings", "s1", owner: "node:t1")

        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", owner: "node:t1")

        assert {:error, {0, :not_owner}} =
                 Store.see(s, "node:t2", "session_settings", "s1", seen_version: 1, reason: "x")
      end

      test "seen never passes wanted, never goes back, needs a reason", %{store: s} do
        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", owner: "node:t1")

        assert {:error, {0, :seen_ahead_of_wanted}} =
                 Store.see(s, "node:t1", "session_settings", "s1", seen_version: 2, reason: "x")

        assert {:error, {0, :seen_without_reason}} = Store.see(s, "node:t1", "session_settings", "s1", seen_version: 1)
        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", [])
        {:ok, _} = Store.see(s, "node:t1", "session_settings", "s1", seen_version: 2, reason: "ok")

        assert {:error, {0, :seen_went_back}} =
                 Store.see(s, "node:t1", "session_settings", "s1", seen_version: 1, reason: "x")
      end

      test "want merge: keeps other data keys", %{store: s} do
        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", owner: "node:t1", data: %{"model" => "a", "t" => 1})

        assert {:ok, %{data: %{"model" => "b", "t" => 1}}} =
                 Store.want(s, "lili", "session_settings", "s1", merge: %{"model" => "b"})
      end

      test "compare-and-set on expect", %{store: s} do
        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", owner: "node:t1", expect: 0)
        assert {:error, {0, {:conflict, 1}}} = Store.want(s, "lili", "session_settings", "s1", expect: 0)
        assert {:ok, %{version: 2}} = Store.want(s, "lili", "session_settings", "s1", expect: 1)
      end

      test "requests: idempotent send, forward-only moves, final is final", %{store: s} do
        f = [topic: "t1", owner: "session:a", data: %{"text" => "hi"}]
        assert {:ok, %Record{state: "new"}} = Store.request(s, "lili", "message", "m1", f)
        assert {:ok, :unchanged} = Store.request(s, "lili", "message", "m1", f)
        assert {:error, {0, :id_taken}} = Store.request(s, "hub", "message", "m1", f)
        assert {:ok, %{state: "running"}} = Store.advance(s, "session:a", "message", "m1", "running")
        assert {:ok, %{state: "running"}} = Store.advance(s, "session:a", "message", "m1", "running", reason: "step 2")
        assert {:ok, %{state: "done"}} = Store.advance(s, "session:a", "message", "m1", "done", reason: "read")
        assert {:ok, :unchanged} = Store.advance(s, "session:a", "message", "m1", "done")
        assert {:error, {0, {:final, "done"}}} = Store.advance(s, "session:a", "message", "m1", "failed")
      end

      test "sender may only cancel", %{store: s} do
        {:ok, _} = Store.request(s, "lili", "message", "m1", topic: "t1", owner: "session:a")
        assert {:error, {0, :not_owner}} = Store.advance(s, "lili", "message", "m1", "done")
        assert {:ok, %{state: "cancelled"}} = Store.advance(s, "lili", "message", "m1", "cancelled", reason: "nvm")
      end

      test "ending a wanted record cancels its open requests in the same write", %{store: s} do
        {:ok, _} = Store.want(s, "lili", "watch", "w1", topic: "t1", owner: "node:t1")
        {:ok, _} = Store.request(s, "hub", "wake", "k1", topic: "t1", owner: "session:a", parent: "watch:w1")
        {:ok, _} = Store.request(s, "hub", "wake", "k2", topic: "t1", owner: "session:a", parent: "watch:w1")
        {:ok, _} = Store.advance(s, "session:a", "wake", "k2", "done", reason: "woke")

        assert {:ok, [%{state: "ending"}, %{id: "k1", state: "cancelled"}]} =
                 Store.finish(s, "lili", "watch", "w1", "stop")

        assert %{state: "done"} = Store.get(s, "wake", "k2", "request")

        assert {:ok, %{state: "cancelled"}} =
                 Store.request(s, "hub", "wake", "k3", topic: "t1", owner: "session:a", parent: "watch:w1")

        assert {:error, {0, :ending}} = Store.want(s, "lili", "watch", "w1", [])
      end

      test "a batch is all-or-nothing", %{store: s} do
        ops = [
          {:want, "session_settings", "s1", %{owner: "node:t1"}},
          {:see, "session_settings", "s1", %{seen_version: 5, reason: "x"}}
        ]

        assert {:error, {1, :not_owner}} = Store.write(s, "lili", ops)
        assert Store.get(s, "session_settings", "s1", "wanted") == nil
      end

      test "pull by cursor sees every change once, in order", %{store: s} do
        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", topic: "t1", owner: "node:t1")
        {:ok, _} = Store.want(s, "lili", "session_settings", "s2", topic: "t2", owner: "node:t2")
        {recs, c1} = Store.since(s, 0)
        assert Enum.map(recs, & &1.id) == ["s1", "s2"]
        {:ok, _} = Store.want(s, "lili", "session_settings", "s1", [])
        {recs, c2} = Store.since(s, c1)
        assert [%{id: "s1", version: 2}] = recs
        assert {[], ^c2} = Store.since(s, c2)
        assert {[%{id: "s2"}], _} = Store.since(s, 0, topic: "t2")
        assert Store.last_seq(s) == c2
      end

      test "cursors persist in the reader's store", %{store: s} do
        assert Store.cursor(s, "node:t1", "hub") == 0
        :ok = Store.put_cursor(s, "node:t1", "hub", 42)
        assert Store.cursor(s, "node:t1", "hub") == 42
      end

      test "forget: final requests and gone wanted records", %{store: s} do
        {:ok, _} = Store.request(s, "lili", "message", "m1", topic: "t1", owner: "session:a")
        assert {:error, {0, :not_final}} = Store.write(s, "lili", [{:forget, "message", "m1", "request"}])
        {:ok, _} = Store.advance(s, "session:a", "message", "m1", "done", reason: "ok")
        {:ok, _} = Store.write(s, "lili", [{:forget, "message", "m1", "request"}])
        assert Store.get(s, "message", "m1", "request") == nil

        {:ok, _} = Store.want(s, "lili", "watch", "w1", topic: "t1", owner: "node:t1")
        {:ok, _} = Store.finish(s, "lili", "watch", "w1", "stop")
        assert {:error, {0, :owner_not_done}} = Store.write(s, "lili", [{:forget, "watch", "w1", "wanted"}])
        {:ok, _} = Store.see(s, "node:t1", "watch", "w1", seen_version: 2, state: "gone", reason: "stopped")
        {:ok, _} = Store.write(s, "lili", [{:forget, "watch", "w1", "wanted"}])
        assert Store.pair(s, "watch", "w1") == %{wanted: nil, seen: nil}
      end
    end
  end

  test "hints are broadcast on write" do
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    s = conn_store()
    :ok = Store.subscribe(Store.store_id(s))
    {:ok, r} = Store.want(s, "lili", "session_settings", "s1", owner: "node:t1")
    seq = r.seq
    source = Store.store_id(s)
    assert_receive {:records_hint, ^source, ^seq}
  end

  test "writers of one conn from many processes never nest a transaction" do
    s = conn_store()

    results =
      1..16
      |> Task.async_stream(
        fn i ->
          for j <- 1..20, do: Store.want(s, "lili", "session_settings", "s#{i}_#{j}", owner: "node:t1")
        end,
        max_concurrency: 16,
        timeout: 30_000
      )
      |> Enum.flat_map(fn {:ok, rs} -> rs end)

    assert Enum.reject(results, &match?({:ok, _}, &1)) == []
    assert length(Store.list(s, kind: "session_settings", half: "wanted")) == 320
  end
end
