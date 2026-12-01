Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.BusyReattachTest do
  @moduledoc "A reattach mid-turn after a release changed the tool config takes the tools back with the previous config, then applies the new one after the turn."
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.{Conn, Daemon}
  alias Polianka.Test.FakeHarness

  defp boot(opts) do
    id = "br-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-br-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, opts)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> status(id) == :idle end)
    {id, h}
  end

  defp wait(f, ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn -> f.() end)
    |> Enum.find(fn v ->
      v ||
        (
          Process.sleep(20)
          System.monotonic_time(:millisecond) > deadline
        )
    end)

    f.() || flunk("timed out")
  end

  defp status(id),
    do:
      (try do
         Server.info(id).status
       catch
         _, _ -> nil
       end)

  defp configs(h), do: for(%{"req" => "configure_tools", "tools" => t} <- FakeHarness.frames(h), do: t)

  test "busy reattach with a changed config rebinds with the previous config, new one after the turn" do
    {id, h} = boot(strict_tools: true)
    home = Server.info(id).home
    new = List.last(configs(h))
    assert Server.read_tools(home, id) == new
    # pretend the running daemon got an older release's config
    old = Map.put(new, "system_prompt_append", "older release")
    :ok = FakeHarness.set_tools(h, old)
    Server.write_tools(home, id, old)
    :ok = Server.send_message(id, "hold on")
    wait(fn -> Server.info(id).status == :working end)
    n = length(configs(h))
    :ok = FakeHarness.drop_clients(h)
    wait(fn -> length(configs(h)) >= n + 2 end)
    # new config refused (busy), previous config accepted: tools stay owned
    assert [^new, ^old] = configs(h) |> Enum.drop(n) |> Enum.take(2)
    wait(fn -> Server.info(id).status == :working end)
    :ok = FakeHarness.release(h)
    wait(fn -> List.last(configs(h)) == new end)
    wait(fn -> Server.read_tools(home, id) == new end)
  end

  # 22:47Z 2026-11-30: the node came back 285 s after the disconnect, past the owner grace; jcode had
  # failed the overlay closed (prompt append dropped), so neither config matched and every hub tool
  # call failed with "SDK tool owner disconnected" until the turn ended.
  test "busy reattach past the owner grace rebinds with the fail-closed config, new one after the turn" do
    {id, h} = boot(strict_tools: true)
    home = Server.info(id).home
    new = List.last(configs(h))
    closed = Map.delete(new, "system_prompt_append")
    :ok = FakeHarness.set_tools(h, closed)
    :ok = Server.send_message(id, "hold on")
    wait(fn -> Server.info(id).status == :working end)
    n = length(configs(h))

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = FakeHarness.drop_clients(h)
        wait(fn -> length(configs(h)) >= n + 2 end)
        wait(fn -> Server.read_tools(home, id) == closed end)
      end)

    assert [^new, ^closed] = configs(h) |> Enum.drop(n) |> Enum.take(2)
    refute log =~ "could not take the tools back"
    wait(fn -> Server.info(id).status == :working end)
    :ok = FakeHarness.release(h)
    wait(fn -> List.last(configs(h)) == new end)
    wait(fn -> Server.read_tools(home, id) == new end)
  end

  test "rebind candidates: previous config, then both without the prompt append" do
    new = %{"custom" => [], "system_prompt_append" => "new", "owner_token" => "t"}
    old = %{new | "system_prompt_append" => "old"}
    closed = Map.delete(new, "system_prompt_append")
    assert Conn.rebind_configs(old, new) == [old, closed]
    assert Conn.rebind_configs(new, new) == [closed]
    assert Conn.rebind_configs(nil, new) == [closed]
    assert Conn.rebind_configs(nil, closed) == []
  end

  defp sends(h), do: for(%{"req" => "send_message"} = f <- FakeHarness.frames(h), do: f)

  # jcode answers every cancel of a queued steer at once with soft_interrupts_cancelled, as the daemon does
  defp answer_cancel(h, jsid) do
    wait(fn -> Enum.any?(FakeHarness.frames(h), &match?(%{"req" => "cancel_soft_interrupts"}, &1)) end)

    for %{"req" => "cancel_soft_interrupts", "client_ids" => cids} <- FakeHarness.frames(h) do
      :ok =
        FakeHarness.push(h, %{
          "ev" => "soft_interrupts_cancelled",
          "cancelled" => cids,
          "not_queued" => [],
          "session_id" => jsid
        })
    end
  end

  test "a send while jcode runs a turn it started itself waits for that turn" do
    {id, h} = boot([])
    jsid = Server.info(id).jsid
    :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "woken by a background task"})
    wait(fn -> Map.get(:sys.get_state(Polianka.Session.Server.via(id)) |> elem(1), :foreign_turn) == true end)
    :ok = Server.send_message(id, "hub message")
    Process.sleep(100)
    assert sends(h) == []
    :ok = FakeHarness.push(h, %{ev: "turn_done", session_id: jsid})
    wait(fn -> length(sends(h)) == 1 end)
  end

  test "a config refused at turn end is not persisted and is retried after the next turn" do
    {id, h} = boot(strict_tools: true)
    home = Server.info(id).home
    new = List.last(configs(h))
    old = Map.put(new, "system_prompt_append", "older release")
    :ok = FakeHarness.set_tools(h, old)
    Server.write_tools(home, id, old)
    :ok = Server.send_message(id, "hold on")
    wait(fn -> Server.info(id).status == :working end)
    :ok = FakeHarness.drop_clients(h)
    n = length(configs(h))
    wait(fn -> length(configs(h)) >= n + 2 end)
    wait(fn -> Server.info(id).status == :working end)
    :ok = FakeHarness.fail_tools(h, 1)
    m = length(configs(h))
    :ok = FakeHarness.release(h)
    wait(fn -> length(configs(h)) > m end)
    wait(fn -> status(id) == :idle end)
    Process.sleep(200)
    assert Server.read_tools(home, id) == old
    :ok = Server.send_message(id, "hold again")
    wait(fn -> Server.info(id).status == :working end)
    :ok = FakeHarness.release(h)
    wait(fn -> Server.read_tools(home, id) == new end)
  end

  test "a busy reattach whose rebind fails is reported, not treated as bound" do
    {id, h} = boot(strict_tools: true)
    home = Server.info(id).home
    new = List.last(configs(h))
    old = Map.put(new, "system_prompt_append", "older release")
    :ok = FakeHarness.set_tools(h, old)
    Server.write_tools(home, id, old)
    :ok = Server.send_message(id, "hold on")
    wait(fn -> Server.info(id).status == :working end)
    # the new config is refused as busy, then the previous one fails too
    :ok = FakeHarness.fail_tools(h, 1)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        :ok = FakeHarness.drop_clients(h)
        wait(fn -> status(id) == :working and length(configs(h)) >= 3 end)
        Process.sleep(300)
      end)

    assert log =~ "could not take the tools back"
    # the config goes out again after the turn
    n = length(configs(h))
    :ok = FakeHarness.release(h)
    wait(fn -> length(configs(h)) > n end)
  end

  test "sends refused with Already processing a message are re-queued and delivered in order after the turn" do
    {id, h} = boot([])
    jsid = Server.info(id).jsid
    :ok = FakeHarness.busy(h, jsid)
    :ok = Server.send_message(id, "first")
    wait(fn -> length(sends(h)) == 1 end)
    :ok = Server.send_message(id, "second")
    Process.sleep(200)
    assert Server.info(id).status == :working
    :ok = FakeHarness.release(h)
    # first re-sent once jcode's own turn ends, second joins it as a steer (here demoted to a send)
    answer_cancel(h, jsid)
    wait(fn -> Enum.map(sends(h), & &1["content"]) == ["first", "first", "second"] end)
    assert Server.info(id).status == :idle
  end

  test "a refused send never marks the running turn failed" do
    t =
      Polianka.EdgeLink.Native.Turn.observe(%Polianka.EdgeLink.Native.Turn{}, %{"ev" => "text_delta", "text" => "x"}, 0)

    t = Polianka.EdgeLink.Native.Turn.observe(t, %{"ev" => "error", "message" => "Already processing a message"}, 1)
    assert t.error == nil
  end

  defp sdata(id), do: :sys.get_state(Polianka.Session.Server.via(id)) |> elem(1)

  # Bug 2 (06:58Z): a hub message to an idle session whose jcode was in a background swarm wait
  test "jcode reporting idle ends a foreign turn that sent no turn_done: the queued message goes out" do
    {id, h} = boot([])
    jsid = Server.info(id).jsid
    :ok = FakeHarness.push(h, %{ev: "tool_start", session_id: jsid, call_id: "sw1", name: "swarm"})
    wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)
    :ok = Server.send_message(id, "hub message")
    Process.sleep(50)
    assert sends(h) == []
    # the sender and the row learn why it waits
    assert Server.info(id).busy =~ "a turn jcode started itself"
    assert {_, "queued: busy (" <> _} = Map.get(sdata(id), :last_status)
    :ok = FakeHarness.push(h, %{ev: "session_status", session_id: jsid, status: "idle"})
    wait(fn -> length(sends(h)) == 1 end)
  end

  test "a foreign turn that went quiet holds no message: the send starts a turn" do
    Application.put_env(:polianka, :test_session_foreign_stale_ms, 50)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_foreign_stale_ms) end)
    {id, h} = boot([])
    jsid = Server.info(id).jsid
    :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: jsid, text: "woken"})
    wait(fn -> Map.get(sdata(id), :foreign_turn) == true end)
    Process.sleep(80)
    :ok = Server.send_message(id, "hub message")
    wait(fn -> length(sends(h)) == 1 end)
  end

  test "another session's frames on the shared daemon are no foreign turn" do
    {id, h} = boot([])
    :ok = FakeHarness.push(h, %{ev: "text_delta", session_id: "session_swarm_worker_1", text: "worker output"})
    Process.sleep(80)
    refute Map.get(sdata(id), :foreign_turn) == true
    assert Server.info(id).busy == nil
    :ok = Server.send_message(id, "hub message")
    wait(fn -> length(sends(h)) == 1 end)
  end
end
