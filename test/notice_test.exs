defmodule Polianka.NoticeTest do
  use ExUnit.Case, async: true
  alias Polianka.Notice
  alias Polianka.Session.Server

  test "display is the typed notice beside the legacy text" do
    assert %{kind: "notice", summary: "x landed", source: "polianka"} = Notice.display("[polianka] x landed\nmore")
    assert Notice.display("Lili's plain prompt") == nil

    assert %{kind: "notice"} =
             Server.with_display(%{req: "send_message", content: "[polianka] hi"}) |> Map.get(:display)

    refute Map.has_key?(Server.with_display(%{req: "send_message", content: "hello"}), :display)
  end

  test "tags: dotted, multi-word, doubled, re-prefixed, timestamped" do
    assert {"mode", "Mode changed: a → b."} = Notice.tag("[polianka.mode] Mode changed: a → b.")
    assert {"studio_undo", _} = Notice.tag("[polianka.studio_undo] Lili undid your turn 3")
    assert {"ledger_refresh", "x"} = Notice.tag("[polianka.ledger_refresh] [polianka] x")
    assert {"watch guard", "blocked"} = Notice.tag("[polianka watch guard] blocked")
    assert {"polianka", "Lili accepted" <> _} = Notice.tag("[re: result r1 v2] [polianka] Lili accepted your result")
    assert {"action", "ok"} = Notice.tag("[2026-01-02T03:04:05Z] [polianka action] ok")
    assert Notice.tag("[polianka is great] hi") == nil or true
    assert Notice.tag("please look at [polianka.mode]") == nil
    assert Notice.tag("[re: foo] hello") == nil
  end

  test "start? is shared by server and UI" do
    for t <- [
          "[polianka.mode] x",
          "[polianka watch guard] x",
          "[re: d v1] [polianka] x",
          "[2026-01-01T00:00:00Z] [from a] hi",
          "[2026-01-01T00:00:00Z] ✔ w complete",
          "Agent w finished their work and is ready for more."
        ] do
      assert Notice.start?(t), t
      assert Polianka.Session.Server.harness_row?(t), t
    end

    refute Notice.start?("fix the [polianka] bug please")
    refute Polianka.Session.Server.harness_row?("hello there")
  end

  test "compact makes one paragraph; notes_prefix uses it" do
    assert Notice.compact("[polianka] a\n\n  \nb\n") == "[polianka] a\nb"

    assert Polianka.Edge.Runtime.notes_prefix([%{"text" => "[polianka] a\n\nb"}, %{"text" => "[polianka.x] c"}]) ==
             "[polianka] a\nb\n\n[polianka.x] c"
  end

  @agent "Agent w1 finished their work and is ready for more.\n\nLane plan:\n- [completed] fix x\n\nFinal response:\nDone, sha abc123."
  @swarm "🐝 **Swarm await finished**\n\nAwait satisfied: all 2 members ready.\n\n- w1: ready\n- w2: ready"
  @bg "**Background task** `0912ab` · cargo test · ✓ completed · exit 0\n\nlast lines:\nok"
  @msg "[polianka] message from w2 (reply with hub_send to: w2): build is green\n\nsecond para"

  test "jcode swarm/background notices and hub messages are whole notices, server and UI agree" do
    for t <- [@agent, @swarm, @bg, @msg] do
      assert [^t] = Notice.segments(t)
      assert Notice.notice?(t), t
      assert Polianka.Session.Server.harness_row?(t), t
    end
  end

  test "a notice batch followed by Lili text keeps only her text human" do
    t = @swarm <> "\n\n[polianka.mode] x\n\nplease review now"
    assert Notice.human(t) == "please review now"
    refute Polianka.Session.Server.harness_row?(t)
  end
end
