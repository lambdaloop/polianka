defmodule Polianka.Tools.HubUnwatchRouteTest do
  use ExUnit.Case, async: true
  alias Polianka.Tools
  alias Polianka.Watches

  defp r(out, exit \\ 0), do: %{exit: exit, stdout: out, stderr: "", ms: 1, error: false}

  @spec_ %{
    name: "job",
    check: "squeue",
    done_when: %{regex: "DONE"},
    fail_when: %{regex: "FAILED"},
    wake: "check results",
    every: 1
  }

  defp script(outs) do
    {:ok, a} = Agent.start_link(fn -> outs end)

    fn _cmd, _cwd, _t, _env ->
      Agent.get_and_update(a, fn
        [x] -> {x, [x]}
        [x | rest] -> {x, rest}
      end)
    end
  end

  defp start_hub do
    name = :hub_unwatch_route_test_hub
    me = self()

    start_supervised!(
      {Watches,
       name: name,
       cfg: %{
         emit: fn t, _n, p, _tk -> send(me, {:emit, t, p}) end,
         wake: fn _o, _text, _d, _mode -> :delivered end,
         batch_ms: 20,
         min_every: 1,
         run: script([r("RUNNING")])
       }}
    )

    name
  end

  defp ctx(session, hub) do
    me = self()

    %{
      session_id: session,
      topic: "t_uw",
      cwd: "/w",
      watches: hub,
      outbox: fn frame ->
        send(me, {:outbox, frame})
        :ok
      end
    }
  end

  defp watch_id(hub) do
    {:ok, _, _} = Watches.register(hub, @spec_, %{owner: "s1", node: "s1"})
    [%{"id" => id}] = Watches.list(hub)
    id
  end

  test "the owner's hub_unwatch stops the live watch and records the removal" do
    hub = start_hub()
    id = watch_id(hub)
    pid = GenServer.call(hub, {:lookup, id})
    ref = Process.monitor(pid)

    assert {:ok, %{"text" => text}} = Tools.call(ctx("s1", hub), "hub_unwatch", %{"id" => id, "reason" => "done"})
    assert text =~ "removed"
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    assert Watches.list(hub) == []
    assert_receive {:emit, "watch.removed", %{"reason" => "done", "by" => "s1"}}
  end

  test "a session that is neither the owner nor the topic root cannot stop the watch" do
    hub = start_hub()
    id = watch_id(hub)

    assert {:error, msg} = Tools.call(ctx("someone_else", hub), "hub_unwatch", %{"id" => id})
    assert msg =~ "not your watch"
    assert [%{"id" => ^id}] = Watches.list(hub)
  end

  test "an id that is not armed on this edge goes to the core as before" do
    hub = start_hub()

    assert {:ok, _} = Tools.call(ctx("s1", hub), "hub_unwatch", %{"id" => "w_not_armed_here"})
    assert_receive {:outbox, _frame}
  end
end
