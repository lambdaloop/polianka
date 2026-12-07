defmodule Polianka.Records.PresenceTest do
  @moduledoc "Lane D1 `presence` wanted kind (hub home) on the reconciler kit: applied once per version, old mode leaves it to the command."
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Records.{Presence, Store, Switch}

  @k "presence"

  setup do
    s = start_store(:event_store)
    {:ok, log} = Agent.start(fn -> [] end)
    on_exit(fn -> Process.alive?(log) && Agent.stop(log) end)
    %{store: s, log: log}
  end

  defp runner(s, log, fail \\ false) do
    apply = fn cmd ->
      Agent.update(log, &(&1 ++ [cmd]))
      if fail, do: {:error, "root down"}, else: {:ok, %{"accepted" => true}}
    end

    start_runner(s, reconciler: Presence, kinds: [@k], owner: "hub", state: %{store: s, apply: apply})
  end

  defp mode(s, m), do: {:ok, _} = Switch.set(s, "lili", @k, "t1", m)
  defp applied(log), do: Agent.get(log, & &1)

  test "new: the wanted presence is applied once and seen at its version", %{store: s, log: log} do
    mode(s, "new")
    {:ok, w} = Presence.want(s, "lili", "t1", "away", 123, "web")
    runner(s, log)
    seen = await_seen(s, @k, "t1", w.version, 2_000)
    assert seen.reason =~ "applied away"
    assert [%{"op" => "presence", "args" => %{"state" => "away", "until" => 123, "topic" => "t1"}}] = applied(log)
  end

  test "a new version is applied again, the old one is not repeated", %{store: s, log: log} do
    mode(s, "new")
    {:ok, w1} = Presence.want(s, "lili", "t1", "away")
    runner(s, log)
    await_seen(s, @k, "t1", w1.version, 2_000)
    {:ok, w2} = Presence.want(s, "lili", "t1", "present")
    await_seen(s, @k, "t1", w2.version, 2_000)
    Process.sleep(150)
    assert Enum.map(applied(log), & &1["args"]["state"]) == ["away", "present"]
  end

  test "old: nothing is applied and the seen half does not claim it was", %{store: s, log: log} do
    {:ok, w} = Presence.want(s, "lili", "t1", "away")
    runner(s, log)
    Process.sleep(200)
    assert applied(log) == []
    seen = Store.get(s, @k, "t1", "seen")
    assert seen == nil or seen.seen_version != w.version or seen.state == "pending"
  end

  test "a failed apply is not reported applied", %{store: s, log: log} do
    mode(s, "new")
    {:ok, w} = Presence.want(s, "lili", "t1", "away")
    runner(s, log, true)
    Process.sleep(200)
    assert applied(log) != []
    seen = Store.get(s, @k, "t1", "seen")
    refute seen && seen.seen_version == w.version && seen.state == "ok"
  end
end
