Code.require_file("support/fake_harness.exs", __DIR__)

defmodule Polianka.Session.SaveSessionTest do
  @moduledoc "J47: the jcode session is marked saved; busy is retried when the turn ends."
  use ExUnit.Case, async: true
  alias Polianka.Session.{Server, Supervisor}
  alias Polianka.Jcode.Daemon
  alias Polianka.Test.FakeHarness

  defp boot(opts) do
    id = "sv-#{System.unique_integer([:positive])}"
    base = Path.join(System.tmp_dir!(), "pe-sv-#{id}")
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

  defp status(id),
    do:
      (try do
         Server.info(id).status
       catch
         _, _ -> nil
       end)

  defp saves(h), do: for(%{"req" => "set_session_saved"} = f <- FakeHarness.frames(h), do: f)

  test "connect marks the session saved with our id as label" do
    {id, h} = boot([])
    wait(fn -> saves(h) != [] end)
    assert [%{"saved" => true, "label" => ^id}] = saves(h)
  end

  test "busy: retried when the next turn ends" do
    {id, h} = boot(save_busy: 1)
    wait(fn -> length(saves(h)) == 1 end)
    Process.sleep(100)
    assert length(saves(h)) == 1
    :ok = Server.send_message(id, "go")
    wait(fn -> length(saves(h)) == 2 end)
    :ok = Server.send_message(id, "again")
    Process.sleep(200)
    assert length(saves(h)) == 2
  end
end
