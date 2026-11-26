defmodule Polianka.EdgeLink.NativeTest do
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native
  alias Polianka.Session.Server

  defp link(ev), do: Server.link_event(ev)

  test "user event -> user entry with command id" do
    [e] =
      Native.entries(
        link(%{
          "ev" => "user",
          "id" => "session_x:user:ab",
          "session_id" => "session_x",
          "text" => "do it",
          "cmd_id" => "c1"
        })
      )

    assert %{
             "entry_id" => "u:session_x:user:ab",
             "kind" => "user",
             "role" => "user",
             "text" => "do it",
             "cmd_id" => "c1",
             "ts" => ts
           } = e

    assert is_binary(ts)
  end

  test "user event with a command id -> input.delivered injected; without one nothing" do
    ev = link(%{"ev" => "user", "id" => "session_x:user:ab", "sid" => "s_1", "text" => "do it", "cmd_id" => "c1"})

    assert [
             %{
               "node" => "s_1",
               "type" => "input.delivered",
               "payload" => %{"cmd_id" => "c1", "how" => "injected", "node" => "s_1"}
             },
             %{
               "node" => "s_1",
               "type" => "turn.started",
               "payload" => %{"cmd_id" => "c1", "input_id" => "c1", "new_turn" => true}
             }
           ] = Native.protocol_events(ev)

    # a steer or follow-up folded into a running turn is marked: it is read, but starts no turn
    steer =
      link(%{
        "ev" => "user",
        "id" => "session_x:user:ac",
        "sid" => "s_1",
        "text" => "more",
        "cmd_id" => "c2",
        "new_turn" => false
      })

    assert [_, %{"type" => "turn.started", "payload" => %{"cmd_id" => "c2", "new_turn" => false}}] =
             Native.protocol_events(steer)

    assert Native.protocol_events(link(%{"ev" => "user", "id" => "x:user:1", "sid" => "s_1", "text" => "hi"})) == []
  end

  test "text_done -> assistant_text, deterministic id" do
    ev =
      link(%{
        "ev" => "text_done",
        "id" => "session_x:text:b906e7a099d6c9fa",
        "message_id" => "text-1",
        "session_id" => "session_x",
        "sid" => "s_1",
        "text" => "HISTORY: READY-1"
      })

    assert [
             %{
               "entry_id" => "a:session_x:text:b906e7a099d6c9fa",
               "kind" => "assistant_text",
               "role" => "assistant",
               "text" => "HISTORY: READY-1",
               "message_id" => "text-1"
             }
           ] = Native.entries(ev)

    assert Enum.map(Native.entries(ev), & &1["entry_id"]) == Enum.map(Native.entries(ev), & &1["entry_id"])
  end

  test "empty text_done, turn_done, message_accepted, deltas -> nothing" do
    assert Native.entries(link(%{"ev" => "text_done", "id" => "x:text:1", "text" => ""})) == []

    assert Native.entries(link(%{"ev" => "turn_done", "id" => "session_x:turn_done:1", "session_id" => "session_x"})) ==
             []

    assert Native.entries(link(%{"ev" => "message_accepted", "id" => "session_x:accepted:0:"})) == []
    assert Native.entries(link(%{"ev" => "text_delta", "text" => "hi"})) == []
    assert Native.entries(%{"no" => "type"}) == []
  end

  test "tool_start -> tool_call; tool_done -> tool_call (with input) and tool_result" do
    assert [%{"entry_id" => "tc:call_1", "kind" => "tool_call", "tool" => %{"name" => "bash"}}] =
             Native.entries(link(%{"ev" => "tool_start", "call_id" => "call_1", "name" => "bash"}))

    done =
      link(%{
        "ev" => "tool_done",
        "id" => "session_x:tool_done:call_1",
        "call_id" => "call_1",
        "name" => "bash",
        "input" => %{"command" => "ls"},
        "output" => "a\nb"
      })

    assert [
             %{
               "entry_id" => "tc:call_1",
               "kind" => "tool_call",
               "tool" => %{"name" => "bash", "args" => %{"command" => "ls"}}
             },
             %{
               "entry_id" => "tr:call_1",
               "kind" => "tool_result",
               "role" => "tool",
               "text" => "a\nb",
               "tool" => %{"output" => "a\nb"}
             }
           ] =
             Native.entries(done)

    err = link(%{"ev" => "tool_done", "call_id" => "c2", "name" => "read", "output" => "", "error" => "denied"})
    assert [_, %{"text" => "denied", "tool" => %{"error" => "denied"}}] = Native.entries(err)
  end

  # B88: write/edit args keep 256 kB, other tools 16 kB; args_cut says what was cut; edit diff kept
  test "tool args capped per tool with args_cut, edit diff kept" do
    big = String.duplicate("x\n", 20_000)

    w =
      link(%{
        "ev" => "tool_done",
        "call_id" => "cw",
        "name" => "write",
        "input" => %{"path" => "a", "content" => big},
        "output" => "ok"
      })

    assert [%{"tool" => %{"args" => %{"content" => ^big}} = t}, _] = Native.entries(w)
    refute Map.has_key?(t, "args_cut")

    b =
      link(%{
        "ev" => "tool_done",
        "call_id" => "cb",
        "name" => "bash",
        "input" => %{"command" => big},
        "output" => "ok"
      })

    assert [%{"tool" => %{"args" => %{"command" => c}, "args_cut" => %{"command" => 20_001}}}, _] = Native.entries(b)
    assert byte_size(c) <= 16 * 1024 + 3

    e =
      link(%{
        "ev" => "tool_done",
        "call_id" => "ce",
        "name" => "edit",
        "input" => %{},
        "output" => "ok",
        "details" => %{"diff" => " 1 a\n-2 b\n+2 c"}
      })

    assert [_, %{"tool" => %{"diff" => " 1 a\n-2 b\n+2 c"}}] = Native.entries(e)
  end

  test "tool_start with input shows intent and a capped args summary" do
    assert [%{"tool" => %{"name" => "bash", "intent" => "list files", "args" => %{"command" => "ls"}}}] =
             Native.entries(
               link(%{
                 "ev" => "tool_start",
                 "call_id" => "c9",
                 "name" => "bash",
                 "input" => %{"command" => "ls", "intent" => "list files"}
               })
             )

    [%{"tool" => t}] =
      Native.entries(
        link(%{
          "ev" => "tool_start",
          "call_id" => "c8",
          "name" => "write",
          "input" => %{"content" => String.duplicate("x", 5000)}
        })
      )

    refute Map.has_key?(t, "args")
    assert byte_size(t["args_summary"]) <= 2100
  end

  test "tool_exec re-emits the running tc: row with intent and args; tool_done keeps the input" do
    assert [%{"entry_id" => "tc:c7", "tool" => %{"name" => "bash", "intent" => "list", "args" => %{"command" => "ls"}}}] =
             Native.entries(
               link(%{
                 "ev" => "tool_exec",
                 "call_id" => "c7",
                 "name" => "bash",
                 "input" => %{"command" => "ls", "intent" => "list"}
               })
             )

    [%{"entry_id" => "tc:c7", "tool" => t}] =
      Native.entries(
        link(%{"ev" => "tool_exec", "call_id" => "c7", "name" => "bash", "input" => String.duplicate("x", 5000)})
      )

    assert byte_size(t["args_summary"]) <= 2100

    assert [%{"entry_id" => "tc:c7", "tool" => %{"args" => %{"command" => "ls"}}}, _] =
             Native.entries(
               link(%{
                 "ev" => "tool_done",
                 "call_id" => "c7",
                 "name" => "bash",
                 "input" => %{"command" => "ls"},
                 "output" => "a"
               })
             )
  end

  test "tool_exec without input (old daemon) yields no entry" do
    assert [] = Native.entries(link(%{"ev" => "tool_exec", "call_id" => "c7", "name" => "bash"}))
  end
end
