Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.QueueOrderTest do
  @moduledoc "Follow-up batching (J3), Stop ordering (J10/B27), command id dedupe (J6)."
  use ExUnit.Case, async: false
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  setup do
    id = "te-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-te-#{id}")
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

  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)
  defp sent(h), do: for(%{"content" => c} <- reqs(h, "send_message"), do: c)
  defp softs(h), do: for(%{"content" => c} <- reqs(h, "soft_interrupt"), do: c)

  test "J3: queued follow-ups go out together, the first starts the turn, the rest join it", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold one")
    :ok = Server.send_message(id, "two")
    :ok = Server.send_message(id, "three")
    wait(fn -> sent(h) != [] end)
    :ok = FakeHarness.release(h)
    wait(fn -> Enum.take(sent(h), 2) == ["hold one", "two"] end)
    wait(fn -> Enum.take(softs(h), 1) == ["three"] end)
    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "steering" => ["three"], "follow_up" => []}}, 2_000
  end

  test "J10: after a Stop the earlier queue is held until she sends again", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold one")
    :ok = Server.send_message(id, "queued")
    :ok = Server.request(id, %{req: "cancel"})
    wait(fn -> sent(h) != [] end)
    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)

    assert_receive {:session_event, ^id, %{"ev" => "queue_update", "follow_up" => ["queued"], "held" => "stopped"}},
                   2_000

    Process.sleep(100)
    assert sent(h) == ["hold one"]
    :ok = Server.send_message(id, "after")
    wait(fn -> Enum.take(sent(h), 2) == ["hold one", "queued"] end)
    wait(fn -> Enum.take(softs(h), 1) == ["after"] end)
  end

  test "J10: a message sent after the Stop releases the queue at the turn end", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold one")
    :ok = Server.send_message(id, "queued")
    :ok = Server.request(id, %{req: "cancel"})
    :ok = Server.send_message(id, "after stop")
    wait(fn -> sent(h) != [] end)
    :ok = FakeHarness.release(h)
    wait(fn -> Enum.take(sent(h), 2) == ["hold one", "queued"] end)
    wait(fn -> Enum.take(softs(h), 1) == ["after stop"] end)
  end

  test "J6: a re-sent hub command id is taken once", %{id: id, h: h} do
    :ok = Server.send_message(id, "hold hi", cmd_id: "c1")
    :ok = Server.send_message(id, "hold hi", cmd_id: "c1")
    wait(fn -> sent(h) != [] end)
    :ok = FakeHarness.release(h)
    wait(fn -> status(id) == :idle end)
    Process.sleep(100)
    assert sent(h) == ["hold hi"]
  end
end
