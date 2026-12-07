defmodule Polianka.Edge.ActionsLateAttachTest do
  @moduledoc """
  The ghost run, late-attach variant: after a node restart the topic's hosts (and so its Actions.Server) start only
  once the topic is attached again. Recover runs then: the run whose child died with the old node ends failed
  (child gone) with one info line of counts, and a call made before the server exists waits for it.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Polianka.Actions.Server
  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Hosts

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})
    def answer(_id, _text), do: {:error, :no_question}
    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})
    def info(_id), do: %{status: :working}

    defp note(m) do
      send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
      :ok
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "pe-lateattach-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(Path.join(repo, ".pi"))
    hub = %{"actions" => %{"deploy" => %{"run" => "echo deploying", "approve" => "auto"}}}
    File.write!(Path.join([repo, ".pi", "hub.json"]), JSON.encode!(hub))
    on_exit(fn -> File.rm_rf(root) end)
    :persistent_term.put({FakeSession, :test}, self())
    {:ok, root: root, repo: repo, topic: "tla#{System.unique_integer([:positive])}"}
  end

  # the state the old node left: one deploy running, its runner gone with the old node's os process
  defp seed(%{root: root, repo: repo, topic: topic}) do
    id = "act_ghost#{System.unique_integer([:positive])}"
    rt_dir = Path.join([root, "hosts", Base.url_encode64(topic, padding: false), "actions"])
    File.mkdir_p!(rt_dir)
    # the hosts' dev dir: the repo's only topic dir
    log = Path.join([repo, "dev", "topics", "t1", "actions", id <> ".log"])
    File.mkdir_p!(Path.dirname(log))
    File.write!(log, "# deploy · requested by worker-1\n$ [run] echo deploying\n")
    host = %{"os_pid" => "999999", "boot_id" => Polianka.Actions.Liveness.boot_id(), "start_ticks" => 1}

    run = %{
      "id" => id,
      "name" => "deploy",
      "args" => %{},
      "summary" => "deploy",
      "session" => "w1",
      "session_name" => "worker-1",
      "mode" => "build",
      "how" => "auto",
      "state" => "running",
      "started_at" => DateTime.utc_now() |> DateTime.add(-600) |> DateTime.to_iso8601(),
      "log" => log,
      "requesters" => [%{"sid" => "w1", "name" => "worker-1"}],
      "host" => host
    }

    :ok =
      Polianka.Persist.put(:actions_state, Path.join(rt_dir, "actions.json"), %{
        "runs" => [run],
        "queued" => [],
        "keys" => []
      })

    Polianka.Persist.Latest.settle(Path.join(rt_dir, "actions.json"))
    id
  end

  defp runtime(%{root: root, repo: repo}) do
    me = self()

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
      publish: fn _sid, _topic, _ev -> :ok end,
      watch_rows: {[], []},
      host_opts: [watch_cfg: %{run: fn _, _, _, _ -> %{exit: 0, stdout: "", stderr: "", ms: 1, error: false} end}],
      jobs_opts: [jcode_home: root, tmpdir: root, resync_ms: 600_000, tail_ms: 600_000]
    ]

    start_supervised!({Runtime, opts}, id: opts[:name])
    opts[:name]
  end

  defp wait(f, n \\ 250) do
    cond do
      f.() -> :ok
      n == 0 -> flunk("timed out")
      true -> Process.sleep(20) && wait(f, n - 1)
    end
  end

  test "the actions server starts only after a late attach, and its recover fails the ghost run then", c do
    id = seed(c)
    rt = runtime(c)
    topic = c.topic

    # the node is up but the topic is not attached: no hosts, so nothing has recovered the run yet
    Process.sleep(200)
    assert Hosts.actions(topic) == nil

    # a caller racing the hosts' start waits for the server's name instead of a silent noproc
    Polianka.Config.put_test(:actions_boot_wait_ms, 10_000)
    early = Task.async(fn -> Server.snapshot(Hosts.actions_name(topic)) end)

    # the test config logs warnings only: let the recover line through
    Logger.put_module_level(Server, :info)
    on_exit(fn -> Logger.delete_module_level(Server) end)

    log =
      capture_log([level: :info], fn ->
        Polianka.TestLease.hold(rt, [topic])
        Runtime.handle(rt, %{"op" => "spawn", "session" => "m-#{topic}", "topic" => topic, "role" => "manager"})
        wait(fn -> Hosts.actions(topic) end)
        snap = Task.await(early, 15_000)

        assert [%{"id" => ^id, "state" => "done", "outcome" => "failed", "reason" => "child gone (" <> _} = r] =
                 snap.runs

        send(self(), {:line, r["line"]})
      end)

    assert log =~ ~r/actions #{topic}: recover open=1 failed=1 waited=0/
    assert_received {:line, text}
    assert text =~ "deploy ✗ failed: child gone (its node (os pid 999999) stopped; the runner went with it)"
    assert File.read!(Path.join([c.repo, "dev", "topics", "t1", "actions", id <> ".log"])) =~ "child gone"
  end
end
