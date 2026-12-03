defmodule Polianka.Migrate.FaultTest do
  # Fault points and a run that dies at the edge of every phase. Config test overrides are visible to a process
  # through its $callers, so the window runs in a process that lists the test as its caller.
  use ExUnit.Case, async: false

  alias Polianka.Config
  alias Polianka.Migrate.{FakeLive, Fault, Window}
  alias Polianka.Topic.Owner
  alias Polianka.TopicLink.Catalog

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-ft-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {spec, store} = FakeLive.store(dir)
    start_supervised!(spec)
    FakeLive.flag(["a"])

    on_exit(fn ->
      Owner.thaw_all()
      FakeLive.unflag()
      FakeLive.stop()
      File.rm_rf(dir)
    end)

    FakeLive.start(%{"a" => [head: 5, sessions: [%{"id" => "m1", "status" => "live"}]]})

    opts = [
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

    %{opts: opts, store: store}
  end

  defp enable(fault) do
    Config.put_test(:migration_window_enabled, true)
    Config.put_test(:migration_fault, fault)
  end

  defp in_process(fun) do
    caller = self()

    spawn_monitor(fn ->
      Process.put(:"$callers", [caller])
      send(caller, {:result, fun.()})
    end)
  end

  test "no fault when the key is blank or the window is disabled" do
    assert :ok = Fault.hit("after:close")
    Config.put_test(:migration_fault, "after:close=exit")
    assert :ok = Fault.hit("after:close")
    Config.put_test(:migration_window_enabled, true)
    Config.put_test(:migration_fault, "")
    assert :ok = Fault.hit("after:close")
  end

  test "parse reads point=action pairs" do
    assert %{"a" => "exit", "b:c" => "fail"} = Fault.parse(" a=exit , b:c=fail ")
    assert Fault.parse("") == %{}
    assert Fault.parse(nil) == %{}
  end

  test "fail returns an error, raise raises" do
    enable("x=fail,y=raise")
    assert {:error, {:fault, "x"}} = Fault.hit("x")
    assert_raise RuntimeError, ~r/fault at y/, fn -> Fault.hit("y") end
  end

  test "hang waits until the config is cleared" do
    enable("h=hang")
    {pid, ref} = in_process(fn -> Fault.hit("h") end)
    refute_receive {:result, _}, 150
    Config.put_test(:migration_fault, "")
    assert_receive {:result, :ok}, 2_000
    assert_receive {:DOWN, ^ref, _, ^pid, _}
  end

  for step <- ~w(freeze close drain), pos <- ~w(before after) do
    test "a run killed at #{pos}:#{step} leaves a resumable row, never both owners", %{opts: opts, store: store} do
      enable("#{unquote(pos)}:#{unquote(step)}=exit")
      {_pid, ref} = in_process(fn -> Window.run(opts) end)
      assert_receive {:DOWN, ^ref, _, _, :fault}, 5_000

      row = Catalog.window_get(store)
      assert row["state"] in ~w(preflight frozen closing draining)
      # the catalog owner rows still say live: nothing moved
      assert Catalog.all(store) == %{}

      Config.put_test(:migration_fault, "")
      assert {:ok, %{topics: %{"a" => %{"head_seq" => 5}}}} = Window.resume(opts)
      assert Catalog.all(store) == %{}
    end
  end

  test "a failing close is an abort and thaws", %{opts: opts, store: store} do
    enable("topic:close:a=fail")
    assert {:error, {:fault, "topic:close:a"}} = Window.run(opts)
    assert %{"state" => "aborted"} = Catalog.window_get(store)
    assert Owner.window() == nil
  end
end
