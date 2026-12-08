defmodule Polianka.Events.PresenceChangedTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime
  alias Polianka.Records.{Presence, Store}

  # X7: root.ts onPresenceFlip emits presence.changed for the presence op
  setup ctx do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-pres-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    store = Polianka.Records.ReconcilerKit.start_store(:event_store)
    name = :"rtp#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      root: root,
      edge: "e1",
      start: fn _ -> {:ok, self()} end,
      stop: fn _ -> :ok end,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end,
      records_store: if(ctx[:no_store], do: nil, else: store)
    ]

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1"])
    {:ok, rt: name, store: store}
  end

  # a runtime without a records store (a topic node) applies the op directly
  @tag no_store: true
  test "presence op emits presence.changed (forced away, then auto)", %{rt: rt} do
    Runtime.handle(rt, %{"op" => "presence", "topic" => "t1", "args" => %{"state" => "away"}})

    assert_receive {:pub, _, "t1",
                    %{"type" => "presence.changed", "payload" => %{"state" => "away", "cause" => "forced"}}}

    Runtime.handle(rt, %{"op" => "presence", "topic" => "t1", "args" => %{"state" => "auto"}})

    assert_receive {:pub, _, "t1",
                    %{"type" => "presence.changed", "payload" => %{"state" => "present", "cause" => "auto"}}}
  end

  # lane D1 `presence` kind: on the hub the command stores the wanted record and leaves applying it to the hub's
  # reconciler, whose command (marked from_record) applies it
  test "the presence op stores the wanted record, the reconciler's command applies it", %{rt: rt, store: s} do
    reply = Runtime.handle(rt, %{"op" => "presence", "topic" => "t1", "args" => %{"state" => "away", "until" => 5}})
    assert inspect(reply) =~ "stored"
    refute_receive {:pub, _, "t1", %{"type" => "presence.changed"}}, 100

    w = Store.get(s, "presence", "t1", "wanted")
    assert %{"forced" => "away", "until_ms" => 5} = w.data
    assert w.writer == "lili"

    Runtime.handle(rt, Presence.command_of(w))
    assert_receive {:pub, _, "t1", %{"type" => "presence.changed", "payload" => %{"state" => "away"}}}
    assert Store.get(s, "presence", "t1", "wanted").version == w.version
  end
end
