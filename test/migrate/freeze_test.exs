defmodule Polianka.Migrate.FreezeTest do
  # architecture B6a: the global server-side freeze. Window state is process-global, so this file is async: false.
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Migrate.{FakeLive, Freeze}
  alias Polianka.Topic.{Owner, Writer}
  alias Polianka.TopicLink.Catalog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-mig-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    topic = "fz#{System.unique_integer([:positive])}"

    on_exit(fn ->
      Owner.thaw_all()
      Owner.forget(topic)
      Owner.unmark("moved#{topic}")
      File.rm_rf(dir)
    end)

    %{store: store, topic: topic}
  end

  test "freeze makes every topic non-local and frozen, thaw undoes it", %{store: store, topic: topic} do
    assert Owner.local?(topic)
    refute Owner.frozen?(topic)
    assert :ok = Freeze.freeze(store, 7)
    refute Owner.local?(topic)
    refute Owner.local?("anything-else")
    assert Owner.frozen?(topic)
    assert Owner.not_local_text() =~ ~r/^migration window in progress since \d\d:\d\d \(UTC\)$/
    assert Owner.writable?(topic)
    :ok = Freeze.thaw(store)
    assert Owner.local?(topic)
    refute Owner.frozen?(topic)
  end

  test "the catalog row is written with the freeze", %{store: store} do
    :ok = Freeze.freeze(store, 7)
    assert %{"state" => "frozen", "epoch" => 7, "since_ms" => ms} = Catalog.window_get(store)
    assert is_integer(ms)
  end

  test "seal refuses writes through the topic writer, thaw allows them again", %{store: store, topic: topic} do
    :ok = Freeze.freeze(store, 7)
    :ok = Freeze.seal(store)
    refute Owner.writable?(topic)
    assert {:error, :not_local} = Writer.write(topic, "s1", "e1", [], 1_000)
    assert {:error, :not_local} = Writer.write_nowait(topic, "s1", "e1", [])
    assert %{"sealed" => true} = Catalog.window_get(store)
    :ok = Freeze.thaw(store)
    assert Owner.writable?(topic)
  end

  test "a restart rebuilds the window and the moved marks from the catalog rows", %{store: store, topic: topic} do
    moved = "moved#{topic}"
    :ok = Catalog.put(store, moved, %{"owner" => "topic_node", "home" => "m1", "window_epoch" => 7})

    :ok =
      Catalog.window_put(store, %{
        "state" => "draining",
        "epoch" => 7,
        "since_ms" => 1_700_000_000_000,
        "sealed" => true
      })

    refute Owner.frozen?(topic)
    assert :ok = Freeze.restore(store)
    assert %{epoch: 7, sealed: true} = Owner.window()
    refute Owner.local?(topic)
    assert Owner.marks()[moved] == :moved
  end

  test "a finished window restores no freeze", %{store: store, topic: topic} do
    :ok = Catalog.window_put(store, %{"state" => "done", "epoch" => 7, "since_ms" => 1})
    assert :ok = Freeze.restore(store)
    assert Owner.window() == nil
    assert Owner.local?(topic)
  end

  describe "the edge runtime while frozen" do
    setup %{topic: topic} do
      root = Path.join(System.tmp_dir!(), "pe-mig-rt-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(root) end)
      Application.put_env(:polianka, :user_jcode_home, "/nonexistent/pe-test-jcode-home")
      # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
      name = :"mig_rt#{System.unique_integer([:positive])}"

      opts = [
        name: name,
        root: root,
        edge: "e1",
        boot: false,
        hosts: false,
        watch_rows: false,
        root_watch_ms: 0,
        publish: fn _, _, _ -> :ok end
      ]

      unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
      start_supervised!({Runtime, opts}, id: name)

      attach = fn pid ->
        Runtime.handle(name, %{"op" => "topic_attach", "topic" => topic, "args" => %{"topic" => topic, "pid" => pid}})
      end

      %{attach: attach, rt: name}
    end

    test "topic_attach is refused with the window text, close_topic still runs", %{
      attach: attach,
      rt: rt,
      store: store,
      topic: topic
    } do
      assert %{"attached" => true} = attach.("4242")
      :ok = Freeze.freeze(store, 7)

      for _ <- 1..5 do
        refused = attach.("4242")
        refute refused["attached"] == true
        assert inspect(refused) =~ "migration window in progress"
      end

      close =
        Runtime.handle(rt, %{
          "op" => "close_topic",
          "topic" => topic,
          "now" => true,
          "actor" => "migration",
          "via" => "window",
          "cause" => "migration_window"
        })

      refute inspect(close) =~ "migration window in progress"
    end
  end
end
