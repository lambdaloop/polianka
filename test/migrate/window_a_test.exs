defmodule Polianka.Migrate.WindowATest do
  # architecture B6a: phases 1 to 4 against a fake live node (order, aborts, the row before the journal line).
  use ExUnit.Case, async: false

  alias Polianka.Migrate.{FakeLive, Journal, Window}
  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.Catalog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-wa-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a", "b"])

    on_exit(fn ->
      Owner.thaw_all()
      FakeLive.unflag()
      FakeLive.stop()
      File.rm_rf(dir)
    end)

    live = %{
      "a" => [head: 40, sessions: [%{"id" => "m1", "status" => "live"}, %{"id" => "w1", "status" => "live"}]],
      "b" => [head: 7, sessions: [%{"id" => "m2", "status" => "live"}]]
    }

    FakeLive.start(live)

    opts =
      [
        store: store,
        live: FakeLive,
        journal: [dir: Path.join(dir, "migration"), echo: nil],
        preflight: FakeLive.preflight_opts(dir),
        poll_ms: 10,
        stable_ms: 10,
        close_ms: 300,
        drain_ms: 300,
        later_fun: fn _ -> :ok end
      ]

    %{opts: opts, store: store, dir: dir}
  end

  defp phases(epoch, dir), do: for(%{"phase" => p} <- Journal.read(epoch, dir: Path.join(dir, "migration")), do: p)

  test "freeze, then close, then drain, in that order, with a head_seq per topic", %{opts: opts, store: store, dir: dir} do
    assert {:ok, %{epoch: 1, topics: topics, window_ms: ms}} = Window.run(opts)
    assert is_integer(ms)
    assert %{"a" => %{"head_seq" => 40, "step" => "drained"}, "b" => %{"head_seq" => 7}} = topics

    # every close ran while the hub was frozen
    assert [{:close, "a", true}, {:close, "b", true}] = FakeLive.calls()
    assert %{sealed: true} = Owner.window()
    assert %{"state" => "draining", "sealed" => true} = Catalog.window_get(store)

    ph = phases(1, dir)
    first = fn name -> Enum.find_index(ph, &(&1 == name)) end
    assert first.("preflight") < first.("freeze")
    assert first.("freeze") < first.("close")
    assert first.("close") < first.("drain")
  end

  test "the catalog row is written before the journal line", %{opts: opts, store: store} do
    me = self()

    echo = fn text ->
      row = Catalog.window_get(store)
      send(me, {:line, text, row && row["state"]})
    end

    assert {:ok, _} = Window.run(Keyword.put(opts, :journal, Keyword.put(opts[:journal], :echo, echo)))

    lines =
      for _ <- 1..50, reduce: [] do
        acc ->
          receive do
            {:line, text, state} -> [{text, state} | acc]
          after
            0 -> acc
          end
      end

    assert {_, "frozen"} = Enum.find(lines, fn {t, _} -> t =~ "hub frozen" end)
    assert {_, "closing"} = Enum.find(lines, fn {t, _} -> t =~ "all sessions stopped" end)
    assert {_, "draining"} = Enum.find(lines, fn {t, _} -> t =~ "drained and sealed" end)
  end

  test "a session that does not stop aborts and thaws", %{opts: opts, store: store} do
    FakeLive.update(&put_in(&1, [:topics, "a", :stuck], true))
    assert {:error, {:close_timeout, "a", left}} = Window.run(opts)
    assert Enum.any?(left, &(&1 =~ "m1 (live)"))
    assert %{"state" => "aborted", "reason" => reason} = Catalog.window_get(store)
    assert reason =~ "close_timeout"
    assert Owner.window() == nil
    assert Owner.local?("a")
  end

  test "a drain that never settles aborts and thaws", %{opts: opts, store: store} do
    FakeLive.update(&put_in(&1, [:topics, "b", :growing], true))
    assert {:error, {:drain_timeout, "b"}} = Window.run(opts)
    assert %{"state" => "aborted"} = Catalog.window_get(store)
    assert Owner.window() == nil
    assert Owner.writable?("b")
  end

  test "a pending edge outbox holds the drain", %{opts: opts, store: store} do
    FakeLive.update(&%{&1 | outbox: 3})
    assert {:error, {:drain_timeout, _}} = Window.run(opts)
    assert %{"state" => "aborted"} = Catalog.window_get(store)
  end

  test "a failing preflight aborts before anything is frozen or closed", %{opts: opts, store: store} do
    FakeLive.update(&put_in(&1, [:topics, "b", :sessions], [%{"id" => "s9", "status" => "starting"}]))
    assert {:error, {:preflight, lines}} = Window.run(opts)
    assert Enum.any?(lines, &(&1 =~ "b: sessions starting"))
    assert FakeLive.calls() == []
    assert Owner.window() == nil
    assert %{"state" => "aborted"} = Catalog.window_get(store)
  end

  test "the unbuilt later phases abort the window", %{opts: opts, store: store} do
    assert {:error, :boom} = Window.run(Keyword.put(opts, :later_fun, fn _ -> {:error, :boom} end))
    assert %{"state" => "aborted"} = Catalog.window_get(store)
    assert Owner.window() == nil
  end

  test "a second window while one is open is refused", %{opts: opts} do
    assert {:ok, _} = Window.run(opts)
    assert {:error, {:window_open, "draining"}} = Window.run(opts)
  end

  test "the epoch grows with every window", %{opts: opts} do
    assert {:error, :boom} = Window.run(Keyword.put(opts, :later_fun, fn _ -> {:error, :boom} end))
    assert {:ok, %{epoch: 2}} = Window.run(opts)
  end

  test "resume continues an interrupted window", %{opts: opts, store: store} do
    :ok =
      Catalog.window_put(store, %{
        "state" => "closing",
        "epoch" => 4,
        "since_ms" => System.os_time(:millisecond),
        "topics" => %{}
      })

    assert {:ok, %{epoch: 4, topics: %{"a" => %{"head_seq" => 40}}}} = Window.resume(opts)
    assert [{:close, "a", _}, {:close, "b", _}] = FakeLive.calls()
  end

  test "resume refuses a window that is not interrupted", %{opts: opts, store: store} do
    assert {:error, :no_window} = Window.resume(opts)
    :ok = Catalog.window_put(store, %{"state" => "done", "epoch" => 4})
    assert {:error, {:cannot_resume, "done"}} = Window.resume(opts)
  end

  test "rollback before any flip aborts and thaws, a finished window is the rollback after use", %{
    opts: opts,
    store: store
  } do
    assert {:ok, _} = Window.run(opts)
    assert :ok = Window.rollback(opts)
    assert %{"state" => "aborted", "reason" => reason} = Catalog.window_get(store)
    assert reason =~ "operator_rollback"
    assert Owner.window() == nil

    :ok = Catalog.window_put(store, %{"state" => "idle", "epoch" => 9})
    assert {:error, {:cannot_rollback, "idle"}} = Window.rollback(opts)
  end

  test "dry run reads and writes nothing", %{opts: opts, store: store} do
    assert %{ok?: true} = Window.dry_run(opts)
    assert Catalog.window_get(store) == nil
    assert FakeLive.calls() == []
    assert Owner.window() == nil
  end

  test "status gives the row and the journal tail", %{opts: opts} do
    assert %{window: nil, tail: []} = Window.status(opts)
    assert {:ok, _} = Window.run(opts)
    assert %{window: %{"epoch" => 1}, tail: tail} = Window.status(Keyword.put(opts, :tail, 3))
    assert length(tail) == 3
  end
end
