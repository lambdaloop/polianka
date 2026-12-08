defmodule Polianka.Records.ReloadLinkDownTest do
  # recs.qnt `file` with REQ_RECORDS: a forwarded hub release is filed in the topic store whether or not the link
  # to the hub is up; Records.Link pushes it when the link is back and the hub runs it once under the same id, or
  # refuses it past its deadline, which fails it on the node and wakes the requester.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir
  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit, only: [start_store: 1]

  alias Polianka.Actions.HubRelease
  alias Polianka.EdgeLink.HubRun
  alias Polianka.Records.{Requests, Store}
  alias Polianka.Records.Requests.Reload
  alias Polianka.TestWait

  defmodule FakeLink do
    @moduledoc "A topic link that is down until `up/1`; up, it answers asks like the hub (records and hub runs)."
    use GenServer

    alias Polianka.EdgeLink.HubRun
    alias Polianka.TopicLink.RecordsLink

    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
    def up(pid), do: GenServer.call(pid, :up)

    @impl true
    def init(opts), do: {:ok, Map.new(opts) |> Map.put(:up, false)}

    @impl true
    def handle_call(:up, _from, st), do: {:reply, :ok, %{st | up: true}}
    def handle_call(:state, _from, st), do: {:reply, %{phase: if(st.up, do: :synced, else: :down)}, st}
    def handle_call({:ask, _q, _args, _t}, _from, %{up: false} = st), do: {:reply, {:error, :down}, st}

    def handle_call({:ask, q, frame, _t}, _from, st) when q in ~w(hub_run hub_run_status),
      do: {:reply, {:ok, HubRun.topic_res(st.topic, frame, st.hub_opts)}, st}

    def handle_call({:ask, q, args, _t}, _from, st),
      do: {:reply, RecordsLink.serve(st.hub_store, st.topic, q, args), st}
  end

  setup %{tmp_dir: dir} do
    prev = System.get_env("POLIANKA_ROLE")
    System.put_env("POLIANKA_ROLE", "topic")

    on_exit(fn ->
      if prev, do: System.put_env("POLIANKA_ROLE", prev), else: System.delete_env("POLIANKA_ROLE")
    end)

    for rel <- ["scripts/hot-reload.sh", "scripts/restart.sh", "scripts/deploy-jcode.sh"] do
      File.mkdir_p!(Path.join(dir, "scripts"))
      File.write!(Path.join(dir, rel), "exit 0\n")
    end

    test = self()

    exec = fn argv, _o ->
      send(test, {:core_exec, argv})
      %{code: 0, signal: nil, stdout: "reloaded\n", stderr: "", timed_out: false, error: nil}
    end

    node = start_store(:event_store)
    hub = start_store(:event_store)
    # the hub's reload runner on its store, as core/supervisor.ex starts it: it runs the hub's reload requests
    runner =
      start_supervised!(
        {Polianka.Records.Runner,
         store: hub,
         reconciler: Reload,
         owner: "hub",
         kinds: ["reload"],
         sweep_ms: 200,
         state: %{store: hub, hub_run: [checkout: dir, exec: exec]}}
      )

    hub_opts = [checkout: dir, exec: exec, edges: %{}, records_store: hub, runner: runner]
    Polianka.Config.put_test(:test_reload_start, fn topic, frame -> HubRun.topic_res(topic, frame, hub_opts) end)

    link = start_supervised!({FakeLink, topic: "t1", hub_store: hub, hub_opts: hub_opts})
    rl = start_supervised!({Polianka.Records.Link, store: node, topic: "t1", link: link, every_ms: 600_000, name: nil})

    %{node: node, hub: hub, link: link, rl: rl}
  end

  defp run(ctx, rid, extra) do
    d = %{name: "hot-reload-polianka-elixir", run: ["bash", "/r/scripts/hot-reload.sh"]}
    base = fn _argv, _o -> flunk("a forwarded run never runs in the sandbox") end

    opts =
      [
        run: rid,
        records_store: ctx.node,
        topic: "t1",
        manager: "s1",
        tool_req: &Polianka.TopicNode.Link.tool_req(ctx.link, &1, &2),
        poll_ms: 10,
        retry_ms: 10,
        wait_ms: 10_000
      ] ++ extra

    exec = HubRelease.exec_for(d, %{}, base, opts)
    Task.async(fn -> exec.(["bash", "/r/scripts/hot-reload.sh"], %{timeout_ms: 900_000, on_output: nil}) end)
  end

  defp filed(ctx, id) do
    TestWait.until(fn -> Requests.get(ctx.node, "reload", id) end)
    Requests.get(ctx.node, "reload", id)
  end

  test "link down then up: the reload filed on the node runs once on the hub under the same id", ctx do
    task = run(ctx, "r1", [])
    r = filed(ctx, "hub-run-r1")
    assert r.state == "new" and r.owner == "node:t1" and r.writer == "node:t1" and r.topic == "t1"
    assert r.data["action"] == "hot-reload-polianka-elixir" and is_integer(r.deadline_ms)
    refute_received {:core_exec, _}

    FakeLink.up(ctx.link)
    assert %{pushed: 1} = Polianka.Records.Link.sync(ctx.rl)

    assert %{code: 0, error: nil, stdout: "reloaded\n"} = Task.await(task, 10_000)
    assert_received {:core_exec, _}
    refute_received {:core_exec, _}

    hub_rec = Requests.get(ctx.hub, "reload", "hub-run-r1")
    assert hub_rec.state == "done" and hub_rec.owner == "hub"
    assert Requests.get(ctx.node, "reload", "hub-run-r1").state == "done"

    # a second push (lost ack, node restart) runs nothing again
    assert {:ok, :started} = Reload.arrived("t1", r)
    refute_received {:core_exec, _}
    assert %{pushed: 0} = Polianka.Records.Link.sync(ctx.rl)
  end

  test "link down past the deadline: the hub refuses, the node fails the request and wakes the requester", ctx do
    task = run(ctx, "r2", start_window_ms: 1)
    r = filed(ctx, "hub-run-r2")
    TestWait.until(fn -> System.os_time(:millisecond) > r.deadline_ms end)

    FakeLink.up(ctx.link)
    Polianka.Records.Link.sync(ctx.rl)

    res = Task.await(task, 10_000)
    assert res.code == nil and res.error == "link down past the reload deadline"
    refute_received {:core_exec, _}
    assert Requests.get(ctx.hub, "reload", "hub-run-r2") == nil

    failed = Requests.get(ctx.node, "reload", "hub-run-r2")
    assert failed.state == "failed" and failed.reason == "link down past the reload deadline"

    wake = Store.get(ctx.node, "wake", "reload:hub-run-r2", "request")
    assert wake.data["session"] == "s1"
    assert wake.data["line"] == "reload hub-run-r2: failed (link down past the reload deadline)"
  end
end
