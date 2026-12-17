defmodule Polianka.Tools.RefusedTest do
  use ExUnit.Case, async: false
  alias Polianka.Tools
  alias Polianka.Tools.Refused

  setup do
    sid = "s_refused_" <> Integer.to_string(System.unique_integer([:positive]))
    {:ok, _} = Registry.register(Polianka.Registry, {:edge_rt_sid, sid}, nil)
    {:ok, sid: sid}
  end

  defp frame(sid, tool), do: %{"t" => "tool_req", "req_id" => "01REFUSED", "tool" => tool, "session_id" => sid}

  test "a refused queued write is told to its session as a steer, naming the tool and the reason", %{sid: sid} do
    assert :ok = Refused.notify(frame(sid, "hub_ask"), "hub_ask: questions[1].options: give 2-5 options")

    assert_receive {:"$gen_cast", {:host_note, ^sid, text, :steer}}
    assert text =~ "hub_ask was not recorded"
    assert text =~ "give 2-5 options"
    assert text =~ "send it again"
  end

  test "a frame without a session or tool tells nobody and does not raise" do
    assert :ok = Refused.notify(%{"tool" => "hub_ask"}, "x")
    assert :ok = Refused.notify(%{}, "x")
    refute_receive {:"$gen_cast", {:host_note, _, _, _}}, 50
  end

  test "the core-only outbox task tells the session when the call is refused", %{sid: sid} do
    # a ToolReqFrame core refuses at once: a hub_ask with one option
    f = %{
      "t" => "tool_req",
      "req_id" => "01REFUSEDCORE" <> String.slice(sid, -6, 6),
      "tool" => "hub_ask",
      "args" => %{"takeaway" => "q", "questions" => [%{"id" => "a", "question" => "q?", "options" => ["only one"]}]},
      "session_id" => sid,
      "topic" => "t_no_such_topic_for_refusal",
      "cwd" => nil
    }

    res = Polianka.Tools.Dispatch.handle(f)
    refute res["ok"]
    assert :ok = Tools.Ctx.notify_refused(f, res)
    assert_receive {:"$gen_cast", {:host_note, ^sid, text, :steer}}
    assert text =~ "hub_ask was not recorded"
  end

  test "an accepted result tells nobody", %{sid: sid} do
    assert :ok = Tools.Ctx.notify_refused(frame(sid, "hub_post"), %{"ok" => true, "text" => "done"})
    refute_receive {:"$gen_cast", {:host_note, _, _, _}}, 50
  end
end
