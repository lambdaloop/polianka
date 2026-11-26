Code.require_file("../session/support/fake_harness.exs", __DIR__)

defmodule Polianka.Upgrade.LivePidTest do
  @moduledoc """
  A hot upgrade as the running node sees it: suspend a live process, `:sys.change_code` it from the
  previous version, resume, and check that it still answers and kept its state. Run with
  `mix test.upgrade`. Covered here: Actions.Server, Root.Server, Core.ToolHandler, Topic.Server, Session.Server (against
  FakeHarness), Edge.Node.Env, Edge.TopicEdge. The Watches hub is in old_states_test.exs.
  """
  use ExUnit.Case, async: false
  @moduletag :upgrade

  alias Polianka.Edge.TopicEdge
  alias PoliankaWeb.Fixtures

  defp upgrade!(pid, mod) do
    Code.ensure_loaded!(mod)
    vsn = (mod.module_info(:attributes)[:vsn] || [1]) |> hd()
    old_vsn = if is_integer(vsn), do: max(vsn - 1, 0), else: 0
    before = :sys.get_state(pid)
    :ok = :sys.suspend(pid)
    assert :ok = :sys.change_code(pid, mod, old_vsn, [])
    :ok = :sys.resume(pid)
    assert Process.alive?(pid)
    after_ = :sys.get_state(pid)
    {before, after_}
  end

  test "Actions.Server survives suspend, change_code, resume" do
    dir = Fixtures.tmp_dir!("up_actions")
    pid = start_supervised!({Polianka.Actions.Server, [repo: dir]})
    {_b, a} = upgrade!(pid, Polianka.Actions.Server)
    assert is_map(a)
  end

  test "Root.Server survives suspend, change_code, resume" do
    dir = Fixtures.tmp_dir!("up_root")
    pid = start_supervised!({Polianka.Root.Server, [dir: dir, topic: "up-root-#{System.unique_integer([:positive])}"]})
    {_b, a} = upgrade!(pid, Polianka.Root.Server)
    assert is_map(a)
  end

  test "Core.ToolHandler survives suspend, change_code, resume and still answers" do
    Fixtures.start_core()
    dir = Fixtures.tmp_dir!("up_th")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"up_store_#{System.unique_integer([:positive])}"
    {:ok, _} = start_supervised({Polianka.EventStore, path: Path.join(dir, "core.db"), name: name, segment_ms: :off, disk_ms: :off, backup_hour: :off}, id: name)
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    srv = :"up_th_#{System.unique_integer([:positive])}"
    pid = start_supervised!({Polianka.Core.ToolHandler, name: srv, store: name, checkpoint: false})
    {_b, _a} = upgrade!(pid, Polianka.Core.ToolHandler)
    assert Polianka.Core.ToolHandler.projection(srv)
  end

  test "Topic.Server survives suspend, change_code, resume and still serves its projection" do
    Fixtures.start_core()
    topic = "up-topic-#{System.unique_integer([:positive])}"
    {:ok, _} = Polianka.Topic.ensure_started(topic)
    pid = Polianka.Topic.whereis(topic)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    {_b, a} = upgrade!(pid, Polianka.Topic.Server)
    assert a.topic == topic and a.vsn == 4
    assert {:ok, _} = GenServer.call(pid, :projection)
  end

  test "Session.Server survives suspend, change_code, resume and still answers info" do
    alias Polianka.Test.FakeHarness
    id = "up-ss-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-up-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Polianka.Jcode.Daemon.paths(run).api, [])
    on_exit(fn ->
      Polianka.Session.Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)
    {:ok, _} = Polianka.Session.Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    for _ <- 1..250, Polianka.Session.Server.info(id).status != :idle, do: Process.sleep(20)
    pid = GenServer.whereis(Polianka.Session.Server.via(id))
    assert is_pid(pid)
    :ok = :sys.suspend(pid)
    assert :ok = :sys.change_code(pid, Polianka.Session.Server, 5, [])
    :ok = :sys.resume(pid)
    assert Polianka.Session.Server.info(id).status == :idle
  end

  defmodule NoSession do
    @moduledoc false
    def info(_), do: %{status: :idle}
  end

  defp start_node! do
    if Process.whereis(Polianka.Tasks) == nil, do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})
    root = Fixtures.tmp_dir!("up_rt")
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    name = :"up_rt_#{System.unique_integer([:positive])}"
    opts = [name: name, root: root, edge: "e1", boot: false, hosts: false, watch_rows: false, root_watch_ms: 0]
    start_supervised!({Polianka.Edge.Runtime, opts}, id: name)
    name
  end

  test "Edge.Node.Env survives suspend, change_code, resume and still serves the autonomy map" do
    rt = start_node!()
    pid = Process.whereis(Polianka.Edge.Node.Env.name(rt))
    {b, a} = upgrade!(pid, Polianka.Edge.Node.Env)
    assert a == b
    assert is_map(Polianka.Edge.Runtime.sessions(rt))
  end

  test "Edge.TopicEdge survives suspend, change_code, resume and keeps serving its topic" do
    rt = start_node!()
    t = "up-te-#{System.unique_integer([:positive])}"
    assert {:ok, 1} = TopicEdge.run_in(rt, t, fn -> 1 end)
    pid = TopicEdge.whereis(rt, t)
    {b, a} = upgrade!(pid, TopicEdge)
    assert a == b
    assert TopicEdge.whereis(rt, t) == pid
    assert {:ok, 2} = TopicEdge.run_in(rt, t, fn -> 2 end)
  end
end
