defmodule Polianka.Tools.Hub.HubSendTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  # these tests are about started sessions: every hub_spawn here is a start Lili asked for
  setup do: Polianka.Test.ToolHost.lili_starts()
  alias Polianka.EdgeLink.Core
  alias Polianka.Test.ToolHost

  @moduletag :tmp_dir
  @topic "tp_send"
  @root "s_root"

  setup %{tmp_dir: dir} do
    host = ToolHost.boot(dir, edge: nil)
    ToolHost.topic(@topic, @root, name: "send")
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, host.core)
    %{h: @topic, store: host.store, core: host.core, edge: pid}
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} ->
        pushed(me, f)
        fwd(me)

      {:answer_resume, core, result} ->
        answer(me, core, result)

      _ ->
        fwd(me)
    end
  end

  # a `cmds` frame is seen as one `cmd` frame per item
  defp pushed(me, %{"t" => "cmds", "items" => items}),
    do: for(i <- items, do: send(me, {:pushed, Map.put(i, "t", "cmd")}))

  defp pushed(me, f), do: send(me, {:pushed, f})

  # an edge whose resume start fails: acks the resume command with the host's error
  defp answer(me, core, result) do
    receive do
      {:edge_push, %{"t" => "cmds", "items" => items} = f} ->
        pushed(me, f)

        for %{"id" => id, "cmd" => %{"op" => "resume"}} <- items do
          ev = %{
            "id" => "res-" <> id,
            "type" => "command.result",
            "payload" => %{"cmd_id" => id, "status" => "applied", "result" => result}
          }

          seq = (Process.get(:res_seq) || 0) + 1
          Process.put(:res_seq, seq)

          {:ok, _, _} =
            Core.events("ws1", [%{"seq" => seq, "sid" => "cmd:ws1", "topic" => "_cmd:ws1", "ev" => ev}], core)
        end

        answer(me, core, result)

      {:edge_push, f} ->
        pushed(me, f)
        answer(me, core, result)

      _ ->
        answer(me, core, result)
    end
  end

  defp req(n), do: ToolHost.req(n)

  defp call(h, n, tool, args, from, extra \\ %{}) do
    ToolHost.call(h, n, tool, args, from, extra)
  end

  @lili %{"last_human" => %{"text" => "please wake kid up", "at" => 1}}

  defp child(h) do
    assert call(h, 1, "hub_spawn", %{"task" => "x", "name" => "kid"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "spawn"}}}
    "s_" <> String.downcase(req(1))
  end

  test "hub_send's command is a command.created event of the host's command topic", %{h: h, store: store} do
    kid = child(h)
    assert call(h, 3, "hub_send", %{"to" => "kid", "text" => "hi"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid}}}
    {:ok, evs} = Polianka.EventStore.read(store, "_cmd:ws1", 0, 100)

    assert Enum.any?(evs, fn e ->
             e["type"] == "command.created" and e["payload"]["cmd"]["op"] == "rpc" and
               e["payload"]["cmd"]["session"] == kid
           end)
  end

  test "hub_send reaches the target session's edge as a steer by default (interleaved)", %{h: h} do
    kid = child(h)
    r = call(h, 2, "hub_send", %{"to" => "kid", "text" => "please rebase"}, @root)
    assert r["ok"], inspect(r)

    assert_receive {:pushed,
                    %{
                      "t" => "cmd",
                      "cmd" => %{
                        "op" => "rpc",
                        "session" => ^kid,
                        "actor" => "agent",
                        "rpc" => %{"type" => "steer", "message" => m}
                      }
                    }}

    assert m =~ "please rebase"
    # a notice, never a user prompt: jcode's TUI renders "[polianka] ..." as one dim row
    assert String.starts_with?(m, "[polianka] message from ")
    assert m1 = PoliankaWeb.SessionLive.Notes.harness_view(m)
    assert %{kind: :minor, k: "msg"} = m1
    # a resent tool call (same req id) is not delivered twice
    assert call(h, 2, "hub_send", %{"to" => "kid", "text" => "please rebase"}, @root)["ok"]
    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
    # as: follow_up waits for the target's turn to end
    assert call(h, 7, "hub_send", %{"to" => "kid", "text" => "later", "as" => "follow_up"}, @root)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid, "rpc" => %{"type" => "follow_up"}}}}
  end

  test "contact_parent done and message wake the parent; fyi stays a card", %{h: h} do
    _kid = child(h)
    kid = "s_" <> String.downcase(req(1))
    assert call(h, 3, "contact_parent", %{"reason" => "done", "message" => "built it"}, kid)["ok"]

    assert_receive {:pushed,
                    %{"cmd" => %{"op" => "rpc", "session" => @root, "rpc" => %{"type" => "follow_up", "message" => m}}}}

    assert String.starts_with?(m, "[polianka] report from kid (done)")
    assert m =~ "built it"
    assert call(h, 4, "contact_parent", %{"reason" => "message", "message" => "which branch?"}, kid)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => @root, "rpc" => %{"message" => m2}}}}
    assert m2 =~ "reply with hub_send"
    assert call(h, 5, "contact_parent", %{"reason" => "fyi", "message" => "fyi"}, kid)["ok"]
    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
  end

  test "hub_send refuses yourself and unknown targets", %{h: h} do
    refute call(h, 6, "hub_send", %{"to" => @root, "text" => "x"}, @root)["ok"]
    refute call(h, 7, "hub_send", %{"to" => "nobody", "text" => "x"}, @root)["ok"]
  end

  test "hub_send to manager reaches the topic root; to parent the caller's parent", %{h: h} do
    kid = child(h)
    assert call(h, 20, "hub_send", %{"to" => "manager", "text" => "hi boss"}, kid)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => @root, "rpc" => %{"message" => m}}}}
    assert m =~ "hi boss"
    assert call(h, 21, "hub_send", %{"to" => "parent", "text" => "hi parent"}, kid)["ok"]
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => @root, "rpc" => %{"message" => m2}}}}
    assert m2 =~ "hi parent"
  end

  test "hub_send with lili_asked resumes a stopped session and delivers the message; without it, refused", %{h: h} do
    kid = child(h)
    r = call(h, 2, "hub_kill", %{"id" => "kid", "reason" => "done for now"}, @root)
    assert r["ok"], inspect(r)
    flush_pushed()
    r = call(h, 3, "hub_send", %{"to" => "kid", "text" => "carry on"}, @root)
    refute r["ok"]
    assert inspect(r) =~ "target_stopped"
    r = call(h, 4, "hub_send", %{"to" => "kid", "text" => "carry on", "lili_asked" => true}, kid)
    refute r["ok"], "only the manager resumes"
    r = call(h, 5, "hub_send", %{"to" => "kid", "text" => "carry on", "lili_asked" => true}, @root)
    refute r["ok"], "no message from Lili in this turn"
    assert inspect(r) =~ "no message from Lili"
    r = call(h, 6, "hub_send", %{"to" => "kid", "text" => "carry on", "lili_asked" => true}, @root, @lili)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "resume", "session" => ^kid}}}
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid, "rpc" => %{"message" => m}}}}
    assert m =~ "carry on"
  end

  test "an explicit resume whose start fails returns the host's error, not a delivered message", %{
    h: h,
    core: core,
    edge: edge
  } do
    _kid = child(h)
    assert call(h, 2, "hub_kill", %{"id" => "kid", "reason" => "done for now"}, @root)["ok"]
    flush_pushed()
    send(edge, {:answer_resume, core, %{"accepted" => false, "error" => "resume failed: refusing writable bind /w"}})
    r = call(h, 3, "hub_send", %{"to" => "kid", "text" => "carry on", "lili_asked" => true}, @root, @lili)
    refute r["ok"], inspect(r)
    assert r["text"] =~ "resume failed: refusing writable bind /w"
  end

  test "a retry of a call that waited on an explicit resume gets its reply and does not run again", %{h: h} do
    kid = child(h)
    assert call(h, 2, "hub_kill", %{"id" => "kid", "reason" => "done for now"}, @root)["ok"]
    flush_pushed()
    args = %{"to" => "kid", "text" => "carry on", "lili_asked" => true}
    r = call(h, 3, "hub_send", args, @root, @lili)
    assert r["ok"], inspect(r)
    assert_receive {:pushed, %{"cmd" => %{"op" => "resume", "session" => ^kid}}}
    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => ^kid}}}
    flush_pushed()
    seq = ToolHost.last_seq(h)
    assert call(h, 3, "hub_send", args, @root, @lili)["ok"]
    assert ToolHost.last_seq(h) == seq, "the retry ran the tool again"
  end

  @models [
    %{"provider" => "anthropic", "id" => "claude-opus-5-5"},
    %{"provider" => "anthropic", "id" => "claude-sonnet-5-5"},
    %{"provider" => "openai", "id" => "gpt-5"}
  ]

  defp call_m(h, n, args, from) do
    ToolHost.call(h, n, "hub_send", args, from, %{"models" => @models})
  end

  test "hub_send model + thinking alone switches a descendant, the short name resolved to the catalog entry", %{h: h} do
    kid = child(h)
    r = call_m(h, 30, %{"to" => "kid", "model" => "sonnet", "thinking" => "high"}, @root)
    assert r["ok"], inspect(r)
    assert r["text"] =~ "claude-sonnet-5-5" and r["text"] =~ "thinking high"

    assert_receive {:pushed,
                    %{
                      "cmd" => %{
                        "op" => "rpc",
                        "session" => ^kid,
                        "actor" => "agent",
                        "rpc" => %{
                          "type" => "set_model",
                          "provider" => "anthropic",
                          "modelId" => "claude-sonnet-5-5",
                          "level" => "high"
                        }
                      }
                    }}

    # nothing else was sent: no text, no message
    refute_receive {:pushed, %{"cmd" => %{"rpc" => %{"message" => _}}}}, 100
    # thinking alone
    assert call_m(h, 31, %{"to" => "kid", "thinking" => "low"}, @root)["ok"]

    assert_receive {:pushed,
                    %{"cmd" => %{"session" => ^kid, "rpc" => %{"type" => "set_thinking_level", "level" => "low"}}}}
  end

  test "hub_send model with a text switches first, then delivers the message", %{h: h} do
    kid = child(h)
    assert call_m(h, 32, %{"to" => "kid", "model" => "gpt-5:xhigh", "text" => "go on"}, @root)["ok"]

    assert_receive {:pushed,
                    %{
                      "cmd" => %{
                        "session" => ^kid,
                        "rpc" => %{
                          "type" => "set_model",
                          "modelId" => "gpt-5",
                          "provider" => "openai",
                          "level" => "xhigh"
                        }
                      }
                    }}

    assert_receive {:pushed, %{"cmd" => %{"session" => ^kid, "rpc" => %{"type" => "steer", "message" => m}}}}
    assert m =~ "go on"
  end

  test "hub_send model without a catalog passes the name to the host", %{h: h} do
    kid = child(h)
    assert call(h, 33, "hub_send", %{"to" => "kid", "model" => "anthropic/claude-sonnet-5-5:high"}, @root)["ok"]

    assert_receive {:pushed,
                    %{
                      "cmd" => %{
                        "session" => ^kid,
                        "rpc" => %{"type" => "set_model", "model" => "anthropic/claude-sonnet-5-5", "level" => "high"}
                      }
                    }}
  end

  test "hub_send model is for descendants only; an unknown model or level is refused and nothing is sent", %{h: h} do
    kid = child(h)
    flush_pushed()
    r = call_m(h, 34, %{"to" => "manager", "model" => "sonnet"}, kid)
    refute r["ok"]
    assert inspect(r) =~ "descendants"
    r = call_m(h, 35, %{"to" => "kid", "model" => "nonesuch-model"}, @root)
    refute r["ok"]
    assert inspect(r) =~ "unknown model"
    assert inspect(r) =~ "nonesuch-model"
    r = call_m(h, 36, %{"to" => "kid", "model" => "sonnet", "thinking" => "turbo"}, @root)
    refute r["ok"]
    assert inspect(r) =~ "unknown thinking level"
    assert inspect(r) =~ "valid: off, minimal, low, medium, high, xhigh"
    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
  end

  defp flush_pushed do
    receive do
      {:pushed, _} -> flush_pushed()
    after
      100 -> :ok
    end
  end
end
