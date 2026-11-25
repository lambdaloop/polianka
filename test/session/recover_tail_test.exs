Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.RecoverTailTest do
  @moduledoc "Recovery after a relaunch reads only a recent tail of the jcode record, never the whole history."
  use ExUnit.Case, async: true
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  setup do
    id = "rt-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-rt-#{id}")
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
    {:ok, id: id, h: h, home: home, run: run, base: base}
  end

  # a wait that succeeds returns at once; the bound only matters on a loaded machine
  defp wait(f, ms \\ 30_000) do
    deadline = System.monotonic_time(:millisecond) + ms
    Stream.repeatedly(fn -> f.() end)
    |> Enum.find(fn v -> v || (Process.sleep(20); System.monotonic_time(:millisecond) > deadline) end)
    f.() || flunk("timed out")
  end

  defp reqs(h, r), do: for(%{"req" => ^r} = f <- FakeHarness.frames(h), do: f)

  test "unconfirmed inputs are checked against a bounded tail and only the missing one is sent again",
       %{id: id, h: h, home: home, run: run, base: base} do
    state = %{"id" => id, "jsid" => "fake-1", "inflight" => [%{"text" => "first ask"}, %{"text" => "second ask"}]}
    File.write!(Path.join(home, "polianka-session.#{id}.json"), JSON.encode!(state))
    {:ok, _} = Supervisor.start(id: id, home: home, run: run, cwd: base, policy: %{})
    wait(fn -> reqs(h, "peek_session") != [] end)
    assert reqs(h, "get_history") == []
    [%{"id" => rid, "limit" => limit, "session_id" => "fake-1"}] = reqs(h, "peek_session")
    assert limit == Server.recover_limit(2) and limit <= 400
    FakeHarness.push(h, %{"ev" => "history", "reply_to" => rid, "session_id" => "fake-1",
                          "messages" => [%{"role" => "user", "content" => "first ask"},
                                         %{"role" => "assistant", "content" => "done"}]})
    wait(fn -> reqs(h, "send_message") != [] end)
    Process.sleep(200)
    assert (for %{"content" => c} <- reqs(h, "send_message"), do: c) == ["second ask"]
  end

  test "the recovery tail is bounded" do
    assert Server.recover_limit(0) == 40
    assert Server.recover_limit(10) == 80
    assert Server.recover_limit(1000) == 400
  end
end
