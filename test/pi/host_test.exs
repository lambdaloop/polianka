defmodule Polianka.Pi.HostTest do
  @moduledoc "The Node pi host (fake backend): edge tools as pi tools, UI requests, persisted msg_id dedupe."
  use ExUnit.Case, async: true

  alias Polianka.Pi
  alias Polianka.Pi.Conn

  @host Path.expand("../../pi-adapter/host.mjs", __DIR__)

  setup do
    n = System.unique_integer([:positive])
    dir = Path.join(System.tmp_dir!(), "ph#{n}")
    File.mkdir_p!(dir)
    sock = Path.join(dir, "e.sock")
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :sessions)
    start_supervised!({Polianka.Local, path: sock, name: Module.concat(__MODULE__, "L#{n}"), router: {Pi, :route_hello, []}})
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, sock: sock, sup: sup, id: "pi_h#{n}"}
  end

  defp start(c, opts) do
    node = System.find_executable("node") || flunk("node not on PATH")
    launch = %{cmd: node, args: [@host, "--backend", "fake", "--session-dir", Path.join(c.dir, "s")], sock: c.sock}
    {:ok, id} = Pi.start_topic([id: c.id, topic: "t", home: c.dir, sup: c.sup, launch: launch] ++ opts)
    :ok = Conn.subscribe(id)
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => file}}, 10_000
    {id, file}
  end

  def echo_tool(tool, args, f),
    do: %{"t" => "tool_res", "req_id" => f["req_id"], "ok" => true, "text" => "#{tool} got #{args["takeaway"]}", "details" => %{}}

  test "welcome tools are pi tools: a call goes to the edge and back", c do
    tools = [%{"name" => "hub_post", "description" => "post", "parameters" => %{"type" => "object", "properties" => %{"takeaway" => %{"type" => "string"}}}}]
    {id, _} = start(c, tools: tools, tool_fun: {__MODULE__, :echo_tool, []})
    {:ok, _} = Conn.send_message(id, ~s(tool:hub_post {"takeaway":"hello"}))
    assert_receive {:pi_event, ^id, %{"type" => "tool_execution_end", "toolName" => "hub_post", "isError" => false}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "tool hub_post: hub_post got hello"}}}, 5_000
  end

  test "UI dialogs reach the edge and resolve with answer_ui", c do
    {id, _} = start(c, tools: [])
    {:ok, _} = Conn.send_message(id, "ui:confirm Deploy?")
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "method" => "confirm", "title" => "Deploy?", "id" => ui}}, 5_000
    assert :ok = Conn.answer_ui(id, ui, %{"confirmed" => true})
    assert_receive {:pi_event, ^id, %{"type" => "ui_closed", "dialog_id" => ^ui, "outcome" => "answered", "via" => "hub"}}
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "confirmed: true"}}}, 5_000
    # B77: a late answer from another surface is refused, not applied twice
    assert {:error, :stale_dialog} = Conn.answer_ui(id, ui, %{"confirmed" => false}, "tui")
  end

  test "B77: plain-string select options are normalized", c do
    {id, _} = start(c, tools: [])
    {:ok, _} = Conn.send_message(id, "ui:select a|b Pick")
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "method" => "select", "id" => ui, "options" => opts}}, 5_000
    assert opts == [%{"label" => "a", "value" => "a"}, %{"label" => "b", "value" => "b"}]
    assert :ok = Conn.answer_ui(id, ui, %{"value" => "b"})
    assert_receive {:pi_event, ^id, %{"type" => "turn_end", "message" => %{"content" => "selected: b"}}}, 5_000
  end

  test "C23: a host-timed-out dialog closes cancelled; open dialogs go stale on host exit", c do
    {id, _} = start(c, tools: [])
    {:ok, _} = Conn.send_message(id, "ui:confirm@100 Soon")
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "id" => ui}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "ui_closed", "dialog_id" => ^ui, "outcome" => "cancelled", "via" => "host"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000

    {:ok, _} = Conn.send_message(id, "ui:confirm Later")
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "id" => ui2}}, 5_000
    %{launcher: l} = :sys.get_state(Conn.whereis(id))
    Pi.Adapter.kill(l)
    assert_receive {:pi_event, ^id, %{"type" => "ui_closed", "dialog_id" => ^ui2, "outcome" => "stale"}}, 5_000
    assert %{dialogs: []} = Conn.info(id)
  end

  test "C22: setStatus is kept per key on the session", c do
    {id, _} = start(c, tools: [])
    {:ok, _} = Conn.send_message(id, "ui:status 1")
    assert_receive {:pi_event, ^id, %{"type" => "ui_request", "method" => "setStatus", "statusKey" => "fake"}}, 5_000
    assert %{ui_status: %{"fake" => "s1"}} = Conn.info(id)
  end

  test "msg_id dedupe survives a host restart", c do
    {id, file} = start(c, tools: [])
    cmd = %{"type" => "prompt", "message" => "once", "msg_id" => "m_once"}
    assert {:ok, %{"disposition" => "handled"}} = Conn.command(id, cmd)
    assert_receive {:pi_event, ^id, %{"type" => "agent_settled"}}, 5_000
    assert File.exists?(file <> ".polianka-msgids.json")

    %{launcher: l} = :sys.get_state(Conn.whereis(id))
    Pi.Adapter.kill(l)
    # B83: a signal death is named, not an anonymous exit code
    assert_receive {:pi_event, ^id, %{"type" => "host_exit", "status" => 137, "reason" => "killed by SIGKILL (signal 9)"}}, 5_000
    assert_receive {:pi_event, ^id, %{"type" => "host_ready", "session_file" => ^file}}, 10_000

    assert {:ok, %{"duplicate" => true}} = Conn.command(id, cmd)
    assert {:ok, %{"total" => 2}} = Conn.command(id, %{"type" => "get_entries"})
  end

  test "B83: describe_exit names signals and codes" do
    assert Pi.Adapter.describe_exit({:shutdown, {:adapter_exit, 143}}) == "killed by SIGTERM (signal 15)"
    assert Pi.Adapter.describe_exit(1) == "exited with code 1"
    assert Pi.Adapter.describe_exit(0) == "exited normally"
  end
end
