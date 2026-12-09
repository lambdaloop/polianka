defmodule Polianka.Edge.HostWiringTest do
  @moduledoc "The per-topic host libraries (actions, watches, jobs) wired into the edge runtime."
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.{Hosts, JobsFeed}
  alias Polianka.Tools
  alias Polianka.Tools.Ctx

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})

    def answer(id, text),
      do:
        (
          note({:answer, id, text})
          {:error, :no_question}
        )

    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})
    def info(_id), do: %{status: :working}

    defp note(m),
      do:
        (
          send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
          :ok
        )
  end

  test "hosts give Actions.Server the topic and topic-scoped action grants" do
    deps = Polianka.Edge.Runtime.HostDeps.actions()
    assert is_function(deps.grants, 1)
    assert Function.info(deps.grants, :type) == {:type, :external}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "pe-hostwire-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(Path.join(repo, ".pi"))

    hub = %{
      "actions" => %{
        "deploy" => %{"run" => "echo deploying {target}", "args" => %{"target" => %{"enum" => ["ext", "hub"]}}}
      }
    }

    File.write!(Path.join([repo, ".pi", "hub.json"]), JSON.encode!(hub))
    # best effort: background hosts may still be writing into root when the test ends
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)
    {:ok, outs} = Agent.start_link(fn -> ["RUNNING", "RUNNING", "all DONE"] end)

    run = fn _cmd, _cwd, _t, _env ->
      out =
        Agent.get_and_update(outs, fn
          [x] -> {x, [x]}
          [x | r] -> {x, r}
        end)

      %{exit: 0, stdout: out, stderr: "", ms: 1, error: false}
    end

    topic = "th#{System.unique_integer([:positive])}"

    opts = [
      name: :"rt#{System.unique_integer([:positive])}",
      root: root,
      edge: "e1",
      repo: repo,
      start: fn o ->
        send(me, {:start, o[:id]})
        {:ok, self()}
      end,
      stop: fn _ -> :ok end,
      worktree: fn _repo, dest, _br ->
        File.mkdir_p!(dest)
        {:ok, dest}
      end,
      session: FakeSession,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end,
      watch_rows: {[], []},
      host_opts: [watch_cfg: %{run: run, batch_ms: 20, min_every: 1}],
      jobs_opts: [jcode_home: root, tmpdir: root, resync_ms: 600_000, tail_ms: 600_000]
    ]

    rt = opts[:name]
    start_supervised!({Runtime, opts}, id: rt)
    Polianka.TestLease.hold(rt, [topic])
    Runtime.handle(rt, %{"op" => "spawn", "session" => "m-#{topic}", "topic" => topic, "role" => "manager"})
    w = "w-#{topic}"

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => w,
      "topic" => topic,
      "role" => "worker",
      "name" => "worker-1",
      "spawn" => %{"mode" => "build"}
    })

    assert_receive {:start, _}, 2_000
    assert_receive {:start, _}, 2_000
    wait(fn -> Hosts.actions(topic) && Hosts.watches(topic) && JobsFeed.whereis(w) end)
    {:ok, rt: rt, topic: topic, w: w, repo: repo}
  end

  defp wait(f, n \\ 100) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("timed out")

      true ->
        Process.sleep(20)
        wait(f, n - 1)
    end
  end

  defp ctx(c, call_id), do: Ctx.build(c.w, c.topic, c.repo, "worker", budget_ms: 5_000) |> Map.put(:call_id, call_id)

  defp count_sends(sid, re, acc \\ 0) do
    receive do
      {:fake, {:send_message, ^sid, text}} -> count_sends(sid, re, if(text =~ re, do: acc + 1, else: acc))
    after
      300 -> acc
    end
  end

  test "hub_action opens an approve card; the answer runs it once; a retried call does not rerun", c do
    w = c.w
    ctx = ctx(c, "call-1")
    assert ctx.actions
    args = %{"name" => "deploy", "args" => %{"target" => "ext"}, "why" => "ship"}
    assert {:ok, %{"text" => text, "details" => %{"ask" => ask}}} = Tools.call(ctx, "hub_action", args)
    assert text =~ "waiting for your manager's approval"
    assert_receive {:pub, ^w, _, %{"type" => "ask.created", "payload" => %{"id" => ^ask, "action_req" => _}}}

    # the web answer arrives as a command with the human actor
    assert %{"accepted" => true} =
             Runtime.handle(c.rt, %{
               "op" => "answer_ask",
               "session" => w,
               "actor" => "human",
               "ask" => ask,
               "option" => "approve"
             })

    assert_receive {:fake, {:send_message, ^w, done}}, 5_000
    assert done =~ ~r/deploy ext ✓ done/
    # the action server owns the outcome: no plain answer delivery
    refute_received {:fake, {:answer, ^w, _}}

    # the same tool call retried: same idempotency key, nothing queued or run again
    assert {:ok, _} = Tools.call(ctx(c, "call-1"), "hub_action", args)
    assert count_sends(w, ~r/deploy ext ✓ done|started/) == 0
    assert %{runs: runs} = Polianka.Actions.Server.snapshot(Hosts.actions_name(c.topic))
    assert length(runs) == 1
  end

  test "hub_watch arms on the topic hub, fires, and wakes the session once", c do
    w = c.w

    spec = %{
      "name" => "job",
      "check" => "squeue",
      "done_when" => %{"regex" => "DONE"},
      "wake" => "check results",
      "every" => "1s"
    }

    assert {:ok, %{"text" => text}} = Tools.call(ctx(c, "call-w"), "hub_watch", spec)
    assert text =~ ~s("job" armed)
    assert_receive {:pub, ^w, _, %{"type" => "watch.registered"}}
    assert {:ok, %{"text" => list}} = Tools.call(ctx(c, "call-l"), "hub_watches", %{})
    assert list =~ "job"
    # the session is working (the fake reports it so): a done wake steers it instead of queueing behind the turn
    assert_receive {:fake, {:request, ^w, %{req: "soft_interrupt", content: wake}}}, 5_000
    assert wake =~ "check results"
    assert count_sends(w, ~r/check results/) == 0
  end

  test "background_progress from the session feeds the node's jobs rows", c do
    w = c.w
    feed = JobsFeed.whereis(w)

    send(
      feed,
      {:session_event, w,
       %{"ev" => "background_progress", "task_id" => "b1", "label" => "train", "summary" => "epoch 1", "done" => false}}
    )

    # the feed answers through the node under 8-BEAM load; 2 s was too tight
    assert_receive {:pub, ^w, _, %{"type" => "subagent.updated", "payload" => row}}, 10_000
    refute row["status"] in ["done", "completed", "finished"]

    send(
      feed,
      {:session_event, w,
       %{"ev" => "background_progress", "task_id" => "b1", "label" => "train", "summary" => "ok", "done" => true}}
    )

    assert_receive {:pub, ^w, _, %{"type" => "subagent.updated", "payload" => done}}, 10_000
    assert done["status"] != row["status"]
  end

  test "a crash in the topic's hosts leaves the runtime and the root alone", c do
    root = Runtime.root(c.rt, c.topic)
    old = Hosts.actions(c.topic)
    Process.exit(old, :kill)
    wait(fn -> (p = Hosts.actions(c.topic)) && p != old end)
    assert Runtime.root(c.rt, c.topic) == root and Process.alive?(root)
  end
end
