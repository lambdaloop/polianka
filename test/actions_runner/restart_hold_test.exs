defmodule Polianka.ActionsRestartHoldTest do
  @moduledoc "B63/B68 (TS c493d33, ca5321c): restart_root once per deploy; runs held across the root's relaunch."
  # not async: one test sets POLIANKA_ROLE=topic, which must not leak into concurrent tests
  use ExUnit.Case, async: false
  alias Polianka.Actions.Server

  @moduletag :tmp_dir

  defp hub(dir, actions) do
    File.mkdir_p!(Path.join(dir, ".pi"))
    File.write!(Path.join(dir, ".pi/hub.json"), JSON.encode!(%{"actions" => actions}))
  end

  defp start(dir, opts \\ []) do
    me = self()
    {exec, opts} = Keyword.pop(opts, :deps_extra)
    {hub_req, opts} = Keyword.pop(opts, :hub_req)

    deps = %{
      emit: fn t, n, p, tk -> send(me, {:ev, t, n, p, tk}) end,
      note: fn sid, text, wake -> send(me, {:note, sid, text, wake}) end,
      manager_line: fn sid, text -> send(me, {:mgr, sid, text}) end,
      post: fn _, _ -> "p_1" end,
      who: fn
        "s1" -> %{name: "worker-1", mode: "build"}
        _ -> nil
      end,
      restart_root: fn sid, why -> send(me, {:restart_root, sid, why}) end,
      env: fn -> [] end
    }

    deps = if exec, do: Map.put(deps, :exec, exec), else: deps
    deps = if hub_req, do: Map.put(deps, :hub_req, hub_req), else: deps

    {:ok, pid} =
      Server.start_link(
        [repo: dir, rt_dir: Path.join(dir, "rt"), dev_dir: Path.join(dir, "dev"), root_sid: "root", deps: deps] ++ opts
      )

    pid
  end

  defp wait_note(sid, re, t \\ 30_000, seen \\ []) do
    receive do
      {:note, ^sid, text, _} -> if text =~ re, do: text, else: wait_note(sid, re, t, [text | seen])
    after
      t -> flunk("no note for #{sid} matching #{inspect(re)}; other notes: #{inspect(Enum.reverse(seen))}")
    end
  end

  # waits for every regex, in any order: held runs finish in either order after the restart
  defp wait_all(_sid, [], _t), do: :ok

  defp wait_all(sid, res, t) do
    receive do
      {:note, ^sid, text, _} ->
        case Enum.split_with(res, &(text =~ &1)) do
          {[_ | _], rest} -> wait_all(sid, rest, t)
          {[], _} -> wait_all(sid, res, t)
        end
    after
      t -> flunk("no note for #{sid} matching #{inspect(res)}")
    end
  end

  test "B63: a good restart_root run relaunches the root once, hosts with it; a failed one does not", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{
        "run" => "echo {msg}",
        "args" => %{"msg" => %{"pattern" => "[a-z]+"}},
        "approve" => "auto",
        "restart_root" => true,
        "restart_hosts" => "all"
      },
      "bad" => %{"run" => "false", "approve" => "auto", "restart_root" => true}
    })

    s = start(dir)
    {:ok, %{details: %{"run" => id}}} = Server.request(s, "s1", %{"name" => "deploy", "args" => %{"msg" => "hi"}})
    wait_note("s1", ~r/deploy hi ✓/)
    assert_receive {:restart_root, "s1", "action deploy"}, 2_000
    refute_receive {:restart_root, _, _}, 100

    assert File.read!(Path.join([dir, "dev/actions", id <> ".log"])) =~
             "session hosts restart once, with the root relaunch"

    {:ok, _} = Server.request(s, "s1", %{"name" => "bad"})
    wait_note("s1", ~r/bad ✗/)
    refute_receive {:restart_root, _, _}, 100
  end

  test "B68: a deploy approved during the root relaunch is held, survives the restart and runs after it", %{
    tmp_dir: dir
  } do
    hub(dir, %{
      "deploy" => %{"run" => "echo {msg}", "args" => %{"msg" => %{"pattern" => "[a-z]+"}}, "approve" => "auto"},
      "ship" => %{"run" => "echo shipped", "approve" => "ask"}
    })

    s = start(dir)
    Server.hold(s, true)

    # auto request during the relaunch: queued behind the restart, not started
    assert {:ok, %{text: text, details: %{"queued" => _}}} =
             Server.request(s, "s1", %{"name" => "deploy", "args" => %{"msg" => "one"}})

    assert text =~ "the root is restarting"
    assert wait_note("s1", ~r/root is restarting right now/) =~ "starts right after the restart"
    refute_receive {:mgr, _, _}, 50

    # a card approved during the relaunch: held too
    {:ok, %{details: %{"ask" => a}}} = Server.request(s, "s1", %{"name" => "ship"})
    :ok = Server.answer(s, a, %{"by" => "human", "option" => "approve"})
    wait_note("s1", ~r/Lili approved ship, but the root is restarting/)
    assert %{runs: [], queued: [_, _]} = Server.snapshot(s)

    # the root restarts (the node goes down with it): held entries survive, start after it
    Process.unlink(s)
    GenServer.stop(s)
    s2 = start(dir, hold_release_ms: 20)
    wait_all("s1", [~r/deploy one ✓/, ~r/ship ✓/], 30_000)
    assert %{queued: [], runs: runs} = Server.snapshot(s2)
    assert Enum.all?(runs, &(&1["state"] == "done" and &1["outcome"] == "ok"))
  end

  test "B68: a relaunch that did not happen releases the held run (hold false)", %{tmp_dir: dir} do
    hub(dir, %{
      "deploy" => %{"run" => "echo {msg}", "args" => %{"msg" => %{"pattern" => "[a-z]+"}}, "approve" => "auto"}
    })

    s = start(dir)
    Server.hold(s, true)
    {:ok, %{details: %{"queued" => _}}} = Server.request(s, "s1", %{"name" => "deploy", "args" => %{"msg" => "two"}})
    refute_receive {:ev, "intent.recorded", _, _, _}, 100
    Server.hold(s, false)
    wait_note("s1", ~r/deploy two ✓/)
  end

  test "a queued run behind an ordinary run is still dropped on restart", %{tmp_dir: dir} do
    hub(dir, %{"slow" => %{"run" => "sleep {n}", "args" => %{"n" => %{"pattern" => "[0-9]"}}, "approve" => "auto"}})
    s = start(dir)
    {:ok, %{details: %{"run" => _}}} = Server.request(s, "s1", %{"name" => "slow", "args" => %{"n" => "3"}})
    {:ok, %{details: %{"queued" => _}}} = Server.request(s, "s1", %{"name" => "slow", "args" => %{"n" => "1"}})
    Process.unlink(s)
    GenServer.stop(s)
    _ = start(dir, hold_release_ms: 20)
    wait_note("s1", ~r/root restarted before it could start/)
  end

  test "B092: a handed-over run finishing after the root restart does not restart the root again", %{tmp_dir: dir} do
    hub(dir, %{"reload" => %{"run" => "sleep 30", "approve" => "auto", "restart_root" => true}})
    me = self()

    exec = fn _argv, o ->
      {_, res} = List.keyfind(o.env, "POLIANKA_ACTION_RESULT", 0)
      File.write!(res, ~s({"state":"restarting","at":"x"}))
      send(me, {:executing, res})
      Process.sleep(:infinity)
    end

    s = start(dir, deps_extra: exec)
    {:ok, _} = Server.request(s, "s1", %{"name" => "reload"})
    assert_receive {:executing, res}, 5_000
    Process.unlink(s)
    Process.exit(s, :kill)
    flush_restarts()

    s2 = start(dir, handoff_poll_ms: 100)
    Process.sleep(300)
    File.write!(res, ~s({"state":"done","ok":true,"ms":1,"line":"restarted"}))
    wait_note("s1", ~r/reload/)
    refute_receive {:restart_root, _, _}, 300
    assert [%{"state" => "done"}] = Server.snapshot(s2).runs
  end

  defp eventually(fun, n \\ 100) do
    cond do
      fun.() ->
        :ok

      n == 0 ->
        flunk("condition not met in time")

      true ->
        Process.sleep(50)
        eventually(fun, n - 1)
    end
  end

  test "a forwarded hub release run is settled from core's verdict after the topic restarts under it", %{tmp_dir: dir} do
    prev = System.get_env("POLIANKA_ROLE")
    System.put_env("POLIANKA_ROLE", "topic")

    on_exit(fn ->
      if prev, do: System.put_env("POLIANKA_ROLE", prev), else: System.delete_env("POLIANKA_ROLE")
    end)

    me = self()
    hub(dir, %{"hot-reload-polianka-elixir" => %{"run" => "sleep 30", "approve" => "auto"}})

    # core never answers this forwarded run: the topic node is going down under it
    lost = fn frame, _timeout ->
      send(me, {:core_req, frame})
      Process.sleep(:infinity)
    end

    s = start(dir, hub_req: lost)
    {:ok, %{details: %{"run" => _}}} = Server.request(s, "s1", %{"name" => "hot-reload-polianka-elixir"})
    assert_receive {:core_req, %{"tool" => "_hub_run", "req_id" => "hub-run-" <> _}}, 5_000
    Process.sleep(300)
    Process.unlink(s)
    Process.exit(s, :kill)
    flush_restarts()

    # the restarted topic asks core for the verdict by request id and settles the run from it
    verdict = fn frame, _timeout ->
      send(me, {:core_req, frame})

      {:ok,
       %{
         "t" => "tool_res",
         "ok" => true,
         "details" => %{
           "state" => "done",
           "ok" => false,
           "exit" => 3,
           "output" => "",
           "timed_out" => false,
           "error" => nil,
           "line" => "hot-reload-polianka-elixir exit 3 (rolled back to /r/prev)",
           "ms" => 5
         }
       }}
    end

    s2 = start(dir, hub_req: verdict, handoff_poll_ms: 100)
    eventually(fn -> match?([%{"state" => "done"}], Server.snapshot(s2).runs) end)

    assert_received {:core_req, %{"tool" => "_hub_run_status", "args" => %{"req_id" => "hub-run-" <> _}}}
    assert [%{"state" => "done", "outcome" => "failed"}] = Server.snapshot(s2).runs
    refute_received {:restart_root, _, _}
  end

  defp flush_restarts do
    receive do
      {:restart_root, _, _} -> flush_restarts()
    after
      0 -> :ok
    end
  end
end
