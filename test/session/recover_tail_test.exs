Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.RecoverTailTest do
  @moduledoc "Recovery after a relaunch sends every unacknowledged input again (ids make that safe on a v2 daemon)."
  use ExUnit.Case, async: true
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  setup context do
    id = "rt-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-rt-#{id}")
    home = Path.join(base, "home")
    run = Path.join(base, "run")
    File.mkdir_p!(home)
    File.mkdir_p!(run)
    {:ok, h} = FakeHarness.start(Daemon.paths(run).api, v2: context[:v2] == true)

    on_exit(fn ->
      Supervisor.stop(id)
      if Process.alive?(h), do: FakeHarness.stop(h)
      File.rm_rf(base)
    end)

    {:ok, id: id, h: h, home: home, run: run, base: base}
  end

  # a wait that succeeds returns at once; the bound only matters on a loaded machine
  defp wait(f, ms \\ 30_000) do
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

  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)

  # jcode answers a cancel of the queued steer at once, as the daemon does
  defp answer_cancel(h) do
    wait(fn -> reqs(h, "cancel_soft_interrupts") != [] end)

    for %{"client_ids" => cids} <- reqs(h, "cancel_soft_interrupts") do
      :ok =
        FakeHarness.push(h, %{
          "ev" => "soft_interrupts_cancelled",
          "cancelled" => cids,
          "not_queued" => [],
          "session_id" => "fake-1"
        })
    end
  end

  test "unacknowledged inputs are sent again after a relaunch, without reading the jcode history", %{
    id: id,
    h: h,
    home: home,
    run: run,
    base: base
  } do
    state = %{"id" => id, "jsid" => "fake-1", "inflight" => [%{"text" => "first ask"}, %{"text" => "second ask"}]}
    File.write!(Path.join(home, "polianka-session.#{id}.json"), JSON.encode!(state))
    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> reqs(h, "send_message") != [] end)
    answer_cancel(h)
    wait(fn -> Server.info(id).status == :idle and length(reqs(h, "send_message")) == 2 end)
    assert reqs(h, "peek_session") == [] and reqs(h, "get_history") == []

    assert for(%{"content" => c} <- reqs(h, "send_message"), do: c)
           |> Enum.map(&String.replace(&1, ~r/^\[Lili · [^\]]*\]\n/, "")) == ["first ask", "second ask"]
  end

  # an input that jcode never acknowledged by id (sent before ids were assigned) cannot be told apart from one
  # she already answered: a relaunch on the v2 branch sends the id-bearing input and leaves that one alone
  @tag v2: true
  test "on the v2 branch an input without a command id is not sent again after a relaunch", %{
    id: id,
    h: h,
    home: home,
    run: run,
    base: base
  } do
    state = %{
      "id" => id,
      "jsid" => "fake-1",
      "inflight" => [%{"text" => "answered before ids"}, %{"text" => "new ask", "cmd_id" => "hub-new-ask"}]
    }

    File.write!(Path.join(home, "polianka-session.#{id}.json"), JSON.encode!(state))
    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> reqs(h, "send_message") != [] end)
    # a resend of the legacy input would follow the first send: give the recovery time to make it
    Process.sleep(300)

    assert for(%{"content" => c} <- reqs(h, "send_message"), do: c)
           |> Enum.map(&String.replace(&1, ~r/^\[Lili · [^\]]*\]\n/, "")) == ["new ask"]
  end
end
