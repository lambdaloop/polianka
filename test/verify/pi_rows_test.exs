defmodule Polianka.Verify.PiRowsTest do
  @moduledoc "Parity verify: host-pi rows G50-G60 through the Node pi host (fake backend)."
  use ExUnit.Case, async: true

  alias Polianka.Pi
  alias Polianka.Pi.{Child, Conn, Import, Sync}

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)

  setup do
    n = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "vpi#{n}_#{System.pid()}")
    File.mkdir_p!(dir)
    sock = Path.join(dir, "e.sock")
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :sessions)
    start_supervised!({Polianka.Local, path: sock, name: Module.concat(__MODULE__, "L#{n}"), router: {Pi, :route_hello, []}})
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, sock: sock, sup: sup, id: "pi_v#{n}"}
  end

  defp start(c, extra \\ %{}) do
    node = System.find_executable("node") || flunk("node not on PATH")
    launch = Map.merge(%{cmd: node, args: [@host, "--backend", "fake", "--session-dir", Path.join(c.dir, "s")], sock: c.sock}, extra)
    {:ok, id} = Pi.start_topic(id: c.id, topic: "t", home: c.dir, sup: c.sup, launch: launch, tools: [])
    :ok = Conn.subscribe(id)
    assert_receive {:pi_event, ^id, %{"type" => "host_ready"}}, 10_000
    id
  end

  defp user_texts(id) do
    {:ok, %{"entries" => es}} = Conn.command(id, %{"type" => "get_entries", "limit" => 500})
    for %{"message" => %{"role" => "user", "content" => t}} <- es, do: t
  end

  test "G50: a prompt sent during compaction is held and runs after it", c do
    id = start(c, %{env: [{"FAKE_PI_COMPACT_MS", "1000"}]})
    assert {:ok, %{"started" => true}} = Conn.compact(id)
    assert_receive {:pi_event, ^id, %{"type" => "compaction_start"}}, 5_000
    assert {:ok, %{"held" => true}} = Conn.send_message(id, "first")
    assert_receive {:pi_event, ^id, %{"type" => "compaction_end"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: first"}}}, 5_000
  end

  test "G51: abort returns before pi finishes unwinding", c do
    id = start(c, %{env: [{"POLIANKA_ABORT_QUICK_MS", "300"}, {"FAKE_PI_ABORT_MS", "2000"}, {"FAKE_PI_DELAY_MS", "4000"}]})
    {:ok, _} = Conn.send_message(id, "long")
    assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}, 5_000
    assert {:ok, %{"aborted" => true, "unwinding" => true}} = Conn.command(id, %{"type" => "abort"})
    refute_received {:pi_event, ^id, %{"type" => "agent_end"}}
    assert_receive {:pi_event, ^id, %{"type" => "agent_end"}}, 5_000
  end

  test "G52: clear_queue returns the queue, send_now runs it at once", c do
    id = start(c, %{env: [{"FAKE_PI_DELAY_MS", "800"}]})
    {:ok, _} = Conn.send_message(id, "long")
    assert_receive {:pi_event, ^id, %{"type" => "agent_start"}}, 5_000
    {:ok, %{"disposition" => "queued"}} = Conn.command(id, %{"type" => "follow_up", "message" => "later"})
    assert {:ok, %{"followUp" => ["later"]}} = Conn.clear_queue(id)
    {:ok, %{"disposition" => "queued"}} = Conn.command(id, %{"type" => "follow_up", "message" => "urgent"})
    assert {:ok, %{"sent" => true, "count" => 1}} = Conn.send_now(id)
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "echo: urgent"}}}, 5_000
    assert user_texts(id) == ["long", "urgent"]
  end

  test "G53: models, set_model, thinking, stats", c do
    id = start(c)
    assert {:ok, %{"models" => ms}} = Conn.models(id)
    assert Enum.any?(ms, &(&1["id"] == "echo-2"))
    assert {:ok, %{"model" => "fake/echo-2"}} = Conn.set_model(id, "fake", "echo-2", "high")
    assert {:ok, %{"level" => "low"}} = Conn.set_thinking_level(id, "low")
    {:ok, _} = Conn.send_message(id, "hi")
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000
    assert {:ok, %{"userMessages" => 1}} = Conn.stats(id)
  end

  test "G56 G57: extensions deduped, -ne, trust flag, child env" do
    l = %{extensions: ["/a.ts"], user: %{"child_extensions" => ["/b.ts", "/a.ts"]}, no_extensions: true, project_trusted: true}
    assert Child.args(l) == ~w(--extension /a.ts --extension /b.ts --no-extensions --project-trusted yes)
    env = Child.env(%{user: %{"child_cache_retention" => "long"}}, [])
    assert {"HERDR_PANE_ID", false} in env and {"PI_CACHE_RETENTION", "long"} in env
  end

  test "G58: a burst of status updates is throttled to first and last", c do
    id = start(c, %{env: [{"POLIANKA_FIRE_MIN_MS", "200"}]})
    {:ok, _} = Conn.send_message(id, "ui:status 20")
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "method" => "setStatus", "statusText" => "s1"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "method" => "setStatus", "statusText" => "s20"}}, 5_000
    {:messages, ms} = Process.info(self(), :messages)
    refute Enum.any?(ms, &match?({:pi_event, _, %{"type" => "ui_request", "method" => "setStatus"}}, &1))
  end

  test "G59 G60: jcode model maps to pi, pi tool results import to jcode" do
    assert Sync.pi_model_of_jcode(%{"model" => "gpt-5", "provider_key" => "x"}) == %{"provider" => "openai", "id" => "gpt-5"}
    assert [%{"role" => "user", "content" => [%{"type" => "text", "text" => "[tool result bash]\nout"}]}] =
             Import.to_jcode_messages([%{"role" => "toolResult", "toolCallId" => "x", "toolName" => "bash", "content" => "out"}])
    assert String.starts_with?(Import.new_session_id(), "session_pi_")
  end
end
