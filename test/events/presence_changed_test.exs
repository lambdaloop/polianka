defmodule Polianka.Events.PresenceChangedTest do
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime

  # X7: root.ts onPresenceFlip emits presence.changed for the presence op
  setup do
    for {name, spec} <- [{Polianka.Tasks, {Task.Supervisor, name: Polianka.Tasks}}],
        Process.whereis(name) == nil,
        do: start_supervised!(spec)

    root = Path.join(System.tmp_dir!(), "pe-pres-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    name = :"rtp#{System.unique_integer([:positive])}"

    opts = [
      name: name,
      root: root,
      edge: "e1",
      start: fn _ -> {:ok, self()} end,
      stop: fn _ -> :ok end,
      publish: fn sid, topic, ev -> send(me, {:pub, sid, topic, ev}) end
    ]

    start_supervised!({Runtime, opts}, id: name)
    Polianka.TestLease.hold(name, ["t1"])
    {:ok, rt: name}
  end

  test "presence op emits presence.changed (forced away, then auto)", %{rt: rt} do
    Runtime.handle(rt, %{"op" => "presence", "topic" => "t1", "args" => %{"state" => "away"}})

    assert_receive {:pub, _, "t1",
                    %{"type" => "presence.changed", "payload" => %{"state" => "away", "cause" => "forced"}}}

    Runtime.handle(rt, %{"op" => "presence", "topic" => "t1", "args" => %{"state" => "auto"}})

    assert_receive {:pub, _, "t1",
                    %{"type" => "presence.changed", "payload" => %{"state" => "present", "cause" => "auto"}}}
  end
end
