Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.TranscriptFramesTest do
  @moduledoc "Compaction rows (J20), text_replace (J17), get_state fields in info (J24)."
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.EdgeLink.Native
  alias Polianka.Test.FakeHarness

  setup do
    id = "tf-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-tf-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> status(id) == :idle end)
    :ok = Server.subscribe(id)
    {:ok, id: id, h: h}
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

  defp push(h, ev), do: FakeHarness.push(h, Map.put(ev, "session_id", "fake-1"))

  test "J20: a compaction is a transcript row and counts in info", %{id: id, h: h} do
    push(h, %{"ev" => "compacted", "message" => "context compacted (12k tokens)"})

    assert_receive {:session_event, ^id,
                    %{"ev" => "compaction", "text" => "context compacted (12k tokens)", "id" => cid}},
                   2_000

    assert Server.info(id).compactions == 1

    [e] =
      Native.entries(%{"type" => "compaction", "id" => cid, "payload" => %{"text" => "context compacted (12k tokens)"}})

    assert e["kind"] == "compaction" and e["text"] =~ "12k"
  end

  test "J17: text_replace restarts the step's text", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold on")
    wait(fn -> status(id) == :working end)
    push(h, %{"ev" => "text_delta", "text" => "old draft"})
    push(h, %{"ev" => "text_replace", "text" => "new"})
    assert_receive {:session_event, ^id, %{"ev" => "text_replace", "text" => "new"}}, 2_000
    push(h, %{"ev" => "text_delta", "text" => " text"})
    push(h, %{"ev" => "text_done"})
    assert_receive {:session_event, ^id, %{"ev" => "text_done", "text" => "new text"}}, 2_000
    FakeHarness.release(h)
  end

  test "J24: info carries the model and thinking level", %{id: id, h: h} do
    push(h, %{"ev" => "model_info", "model" => "m-1", "reasoning_effort" => "high"})
    wait(fn -> Server.info(id)[:thinking] == "high" end)
    assert Server.info(id).model == "m-1"
  end

  test "J36: on hold, the gate and custom tools refuse; released, they run again", %{id: id, h: h} do
    Server.set_held(id, true)

    push(h, %{
      "ev" => "tool_call",
      "name" => "jcode_tool_gate",
      "call_id" => "g1",
      "input" => %{"tool" => "bash", "input" => %{"command" => "ls"}}
    })

    push(h, %{"ev" => "tool_call", "name" => "hub_status", "call_id" => "c1", "input" => %{}})
    wait(fn -> length(results(h)) == 2 end)
    [g, c] = results(h)

    assert JSON.decode!(g["output"]) == %{
             "allow" => false,
             "reason" =>
               "On hold, waiting for your manager or Lili to resume this session. This call did not run. Continue other work. The outcome arrives as a message."
           }

    assert c["error"] =~ "On hold"
    Server.set_held(id, false)

    push(h, %{
      "ev" => "tool_call",
      "name" => "jcode_tool_gate",
      "call_id" => "g2",
      "input" => %{"tool" => "read", "input" => %{"path" => "/tmp/x"}}
    })

    wait(fn -> length(results(h)) == 3 end)
    refute List.last(results(h))["output"] =~ "On hold"
  end

  test "J65: images go with the prompt and the steer", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold look", images: [%{"mime" => "image/png", "data" => "aW1n"}])
    :ok = Server.steer(id, "and this", images: [["image/jpeg", "anBn"]])
    wait(fn -> reqs(h, "soft_interrupt") != [] end)
    assert [%{"images" => [["image/png", "aW1n"]]}] = reqs(h, "send_message")
    assert [%{"content" => "and this", "images" => [["image/jpeg", "anBn"]]}] = reqs(h, "soft_interrupt")
    FakeHarness.release(h)
  end

  test "B24: a turn with no frames for a while is flagged stalled until the next frame", %{id: id, h: h} do
    Application.put_env(:polianka, :test_session_stall_ms, 150)
    on_exit(fn -> Application.delete_env(:polianka, :test_session_stall_ms) end)
    :ok = Server.send_message(id, "hold quiet")
    assert_receive {:session_event, ^id, %{"ev" => "stream_stalled"}}, 2_000
    assert Server.info(id).stalled
    push(h, %{"ev" => "text_delta", "text" => "back"})
    assert_receive {:session_event, ^id, %{"ev" => "stream_resumed"}}, 2_000
    refute Server.info(id).stalled
    FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)
    refute_receive {:session_event, ^id, %{"ev" => "stream_stalled"}}, 400
  end

  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)
  defp results(h), do: for(%{"req" => "tool_result"} = f <- FakeHarness.frames(h), do: f)
end
