defmodule Polianka.Root.RuntimeRootTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Prompts

  defmodule FakeSession do
    @moduledoc false
    def send_message(id, text), do: note({:send_message, id, text})
    def answer(_id, _text), do: {:error, :no_question}
    def request(id, body), do: note({:request, id, body})
    def resume(id), do: note({:resume, id})
    def info(_id), do: %{status: :idle}

    defp note(m),
      do:
        (
          send(:persistent_term.get({__MODULE__, :test}), {:fake, m})
          :ok
        )
  end

  @prompts Path.expand("fixtures/prompts", __DIR__)

  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-rootrt-#{System.unique_integer([:positive])}")
    on_exit(fn -> rm_retry(root) end)
    me = self()
    :persistent_term.put({FakeSession, :test}, me)
    name = :"rt#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      root: root,
      edge: "e1",
      prompts_dir: @prompts,
      start: fn o ->
        send(me, {:start, o})
        {:ok, self()}
      end,
      stop: fn _ -> :ok end,
      session: FakeSession,
      publish: fn _, _, _ -> :ok end,
      root_opts: [sweep_ms: 3_600_000]
    ]

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1", "tp"])
    {:ok, rt: name, opts: opts, root: root}
  end

  # a second runtime on its own root dir, with `sessions` already in the registry (an edge restart)
  defp boot_with(sessions, extra) do
    root = Path.join(System.tmp_dir!(), "pe-rootrt-b#{System.unique_integer([:positive])}")
    on_exit(fn -> rm_retry(root) end)
    File.mkdir_p!(root)
    db = Polianka.EdgeStore.open(Path.join(root, "runtime.db"))
    Polianka.EdgeStore.kv_put(db, "sessions", sessions)
    Polianka.EdgeStore.close(db)
    me = self()
    name = :"rtb#{System.unique_integer([:positive])}"

    opts =
      [
        name: name,
        root: root,
        edge: "e1",
        prompts_dir: @prompts,
        start: fn o ->
          send(me, {:start, o})
          {:ok, self()}
        end,
        stop: fn _ -> :ok end,
        session: FakeSession,
        publish: fn sid, _, ev ->
          send(me, {:published, sid, ev})
          :ok
        end,
        boot_opts: [stagger_ms: 0],
        root_opts: [sweep_ms: 3_600_000]
      ] ++ extra

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1", "tp"])
    name
  end

  test "edge restart: reattached manager and child get the composed root prompt" do
    cwd = System.tmp_dir!()

    rt =
      boot_with(
        %{
          "m1" => %{
            "id" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "name" => "m1",
            "status" => "live",
            "cwd" => cwd
          },
          "c1" => %{
            "id" => "c1",
            "topic" => "t1",
            "role" => "worker",
            "name" => "alpha",
            "status" => "live",
            "cwd" => cwd,
            "spawn" => %{"task" => "do it", "mode" => "build"}
          }
        },
        []
      )

    starts =
      for _ <- 1..2,
          do:
            (
              assert_receive({:start, o}, 3_000)
              {o[:id], o[:policy][:system_prompt_append]}
            )

    starts = Map.new(starts)
    root = Runtime.root(rt, "t1")
    assert is_pid(root)
    assert starts["m1"] =~ "## Ledger card" and starts["m1"] != Prompts.for_role("manager", prompts_dir: @prompts)
    assert starts["c1"] =~ "session alpha of topic t1"
  end

  test "a dead root restarts with backoff; 5 deaths in 60 s mark it errored and report it" do
    cwd = System.tmp_dir!()

    rt =
      boot_with(
        %{
          "m1" => %{
            "id" => "m1",
            "topic" => "t1",
            "role" => "manager",
            "name" => "m1",
            "status" => "live",
            "cwd" => cwd
          }
        },
        root_backoff_ms: 40
      )

    assert_receive {:start, _}, 3_000
    p1 = wait_root(rt, [])
    t0 = System.monotonic_time(:millisecond)
    Process.exit(p1, :kill)
    p2 = wait_root(rt, [p1])
    assert System.monotonic_time(:millisecond) - t0 >= 40
    # the root restarted from its saved state (same dir)
    assert Polianka.Root.Server.state(p2).root_sid == "m1"

    seen =
      Enum.reduce(2..4, [p2, p1], fn _, [p | _] = acc ->
        Process.exit(p, :kill)
        [wait_root(rt, acc) | acc]
      end)

    Process.exit(hd(seen), :kill)
    assert_receive {:published, "m1", %{"type" => "session.status", "payload" => %{"status" => "errored"} = pl}}, 2_000
    assert pl["status_detail"] =~ "topic root failed"
    Polianka.TestWait.until(fn -> Runtime.root(rt, "t1") == :errored end)
    assert Runtime.root(rt, "t1") == :errored
  end

  test "a manager carries its slug and nothing exports it back to pi", c do
    tmp = System.tmp_dir!()
    home = Path.join(tmp, "h9-#{System.unique_integer([:positive])}")
    File.mkdir_p!(home)

    Runtime.handle(c.rt, %{
      "op" => "spawn",
      "session" => "m9",
      "topic" => "tp",
      "role" => "manager",
      "home" => home,
      "cwd" => tmp,
      "slug" => "pt"
    })

    Polianka.TestWait.until(fn -> is_pid(Runtime.root(c.rt, "tp")) end)
    root = Runtime.root(c.rt, "tp")
    assert is_pid(root)
    assert :sys.get_state(root).o[:pi_sync] == nil
    assert Runtime.sessions(c.rt)["m9"]["slug"] == "pt"
  end

  defp wait_root(rt, old, n \\ 100) do
    p = Runtime.root(rt, "t1")

    cond do
      is_pid(p) and p not in old ->
        p

      n == 0 ->
        flunk("root not restarted")

      true ->
        Process.sleep(10)
        wait_root(rt, old, n - 1)
    end
  end

  # the root saves its clean marker while it stops, which can race the cleanup
  defp rm_retry(dir, n \\ 20) do
    case File.rm_rf(dir) do
      {:ok, _} ->
        :ok

      _ when n > 0 ->
        Process.sleep(25)
        rm_retry(dir, n - 1)

      _ ->
        File.rm_rf(dir)
    end
  end
end
