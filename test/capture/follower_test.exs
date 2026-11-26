defmodule Polianka.Capture.FollowerTest do
  use ExUnit.Case, async: false

  alias Polianka.EventStore

  @topic "t_cap"
  @models [%{provider: "anthropic", id: "tiny", cost: %{input: 1.0, output: 5.0}}]

  setup do
    dir = Path.join(System.tmp_dir!(), "cap_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    on_exit(fn -> File.rm_rf(dir) end)
    %{store: store}
  end

  defp transport(me) do
    fn _m, ctx, _o ->
      [msg] = ctx.messages
      send(me, {:prompt, msg.content})
      [_, m] = Regex.run(~r/MESSAGE:\n([\s\S]*)$/, msg.content)

      items = [
        %{
          kind: "fact",
          text: "Every video has 4 mice.",
          verbatim: m,
          scope: "topic",
          duplicate_of: nil,
          confidence: 0.6
        }
      ]

      {:ok,
       %{
         content: [%{type: "text", text: JSON.encode!(%{items: items})}],
         usage: %{input: 900, output: 60, cache_read: 0, cache_write: 0, total_tokens: 960},
         stop_reason: "stop"
       }}
    end
  end

  defp input(id, text, actor) do
    %{
      "id" => id,
      "type" => "input.received",
      "node" => "s_1",
      "ts" => "2026-11-23T00:00:00Z",
      "received_at" => "2026-11-23T00:00:00Z",
      "class" => "human",
      "origin" => "elixir",
      "payload" => %{"node" => "s_1", "via" => "web", "actor" => actor, "kind" => "prompt", "text" => text}
    }
  end

  defp ledger(store) do
    me = self()

    EventStore.stream(store, @topic, fn
      %{"type" => "ledger.appended"} = e -> send(me, {:row, e})
      _ -> :ok
    end)

    collect([])
  end

  defp collect(acc) do
    receive do
      {:row, e} -> collect([e | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "human input.received → one proposed ledger entry (fake model)", %{store: store} do
    {:ok, pid} =
      Polianka.Capture.start_link(
        name: nil,
        store: store,
        notify: self(),
        deps: [models: @models, transport: transport(self())]
      )

    send(
      pid,
      {:appended, @topic,
       [%{"type" => "turn.ended", "node" => "s_1", "payload" => %{"last_text_excerpt" => "I counted 3 mice."}}]}
    )

    ev = input("in_1", "no, it's 4 mice in every video", "human")
    {:ok, _} = EventStore.append(store, @topic, [ev])

    send(
      pid,
      {:appended, @topic,
       [ev, input("in_2", "no, it's 4 mice in every video", "agent"), input("in_3", "show me the loss curve", "human")]}
    )

    assert_receive {:prompt, prompt}
    assert prompt =~ "I counted 3 mice."
    assert_receive {:capture_done, %{msg_ref: "in_1"}, {:ok, [%{action: :propose}]}}
    refute_receive {:prompt, _}, 200

    assert [%{"payload" => %{"kind" => "entry", "entry" => e}} = row] = ledger(store)
    assert row["node"] == "s_1" and row["class"] == "agent"
    assert e["status"] == "proposed"
    assert e["type"] == "fact" and e["text"] == "Every video has 4 mice."
    assert e["by"] == %{"kind" => "human", "node" => nil, "via" => "auto_capture"}
    assert e["source"]["by"] == "human" and e["source"]["quote"] == "no, it's 4 mice in every video"
    assert e["why"]["rule"] == "capture" and e["why"]["evidence"] == [%{"ref" => "in_1"}]
    assert e["human_owned"] and e["pinned"]
    assert e["capture"]["msg_ref"] == "in_1" and e["capture"]["confidence"] == 0.6
    assert String.starts_with?(e["id"], "L_cap_")

    # the projection's fold reads it as a proposed entry
    fold = Polianka.Root.Ledger.fold_lines([Map.put(e, "kind", "entry")])
    assert [%{"status" => "proposed"}] = Polianka.Root.Ledger.entries(fold)
  end
end
