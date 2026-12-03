defmodule Polianka.CLI.OpenRunningAttachTest do
  # `topic open` of a manager that is already running, against the real edge runtime (no relaunch).
  # Prints the wall time of each api call so the split by stage can be read from the test output.
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open
  alias Polianka.Edge.{Runtime, SessionTable}

  @moduletag :tmp_dir

  defmodule FakeSession do
    @moduledoc false
    def send_message(_id, _text), do: :ok
    def send_message(_id, _text, _opts), do: :ok
    def note_human(_id, _text), do: :ok
    def info(_id), do: %{status: :idle}
    def info(_id, _timeout), do: %{status: :idle}
    def request(_, _), do: :ok
  end

  defmodule TimedApi do
    @moduledoc false
    # Runtime-backed api for Open. sessions reads the session table without waiting for the topic edges
    # (the production read, Runtime.sessions/0). Each call reports its label and wall time to the test.
    def sessions, do: stage(:sessions, fn -> rows() |> Map.values() end)
    def handle(cmd), do: stage({:handle, cmd["op"]}, fn -> Runtime.handle(rt(), cmd) end)
    def info(sid), do: stage(:info, fn -> info_of(sid) end)
    def topic_name(_t), do: nil
    def create(_name, _kw), do: {:error, "no create in this test"}

    defp info_of(sid) do
      row = rows()[sid] || %{}
      %{id: sid, home: row["home"], run: row["run"], jsid: row["jsid"]}
    end

    defp rt, do: :persistent_term.get({__MODULE__, :rt})
    defp rows, do: SessionTable.all(SessionTable.table_of(rt()))

    defp stage(label, fun) do
      t0 = System.monotonic_time(:microsecond)
      r = fun.()

      send(
        :persistent_term.get({__MODULE__, :test}),
        {:stage, label, (System.monotonic_time(:microsecond) - t0) / 1000}
      )

      r
    end
  end

  setup %{tmp_dir: dir} do
    unless Process.whereis(Polianka.Tasks), do: start_supervised!({Task.Supervisor, name: Polianka.Tasks})

    rt = :rt_open_running_attach

    {:ok, _} =
      Runtime.start_link(
        name: rt,
        root: Path.join(dir, "rt"),
        edge: "edgeh",
        link: nil,
        start: fn _ -> {:ok, self()} end,
        stop: fn _ -> :ok end,
        session: FakeSession
      )

    Polianka.TestLease.hold(rt, ["t1"])
    :persistent_term.put({TimedApi, :rt}, rt)
    :persistent_term.put({TimedApi, :test}, self())
    on_exit(fn -> :persistent_term.erase({TimedApi, :rt}) end)

    Runtime.handle(rt, %{
      "op" => "spawn",
      "session" => "m1",
      "topic" => "t1",
      "role" => "manager",
      "name" => "m1",
      "spawn" => %{"task" => "do", "done_when" => "d"}
    })

    assert Polianka.TestWait.until(fn -> match?(%{"status" => "live"}, Runtime.sessions(rt)["m1"]) end, 5_000)

    folder = Path.join(dir, "proj")
    File.mkdir_p!(folder)

    Runtime.replace_topic_state(rt, "t1", fn st ->
      SessionTable.update(st.stab_pid, st.stab, "m1", fn row ->
        row
        |> Map.put("slug", "proj")
        |> Map.put("cwd", folder)
        |> Map.put("status", "idle")
        |> Map.put("home", Path.join(dir, "home"))
        |> Map.put("run", Path.join(dir, "run"))
        |> Map.put("jsid", "session_live")
      end)

      st
    end)

    %{folder: folder, opts: [api: TimedApi, state_dir: Path.join(dir, "state"), host: "edge1", wait_ms: 0]}
  end

  test "topic open of a running manager attaches it and resumes nothing", %{folder: folder, opts: opts} do
    {total, res} = timed(fn -> Open.run("proj", folder, %{}, opts) end)
    calls = collect([])
    IO.puts("running-manager attach total: #{Float.round(total, 2)} ms")
    for {label, ms} <- calls, do: IO.puts("running-manager attach stage #{inspect(label)}: #{Float.round(ms, 2)} ms")

    assert {:exec, argv} = res
    assert Enum.any?(Enum.chunk_every(argv, 2, 1, :discard), &(&1 == ["--resume", "session_live"]))

    labels = calls |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    assert labels == [:sessions, {:handle, "topic_attach"}, :info]
  end

  defp timed(fun) do
    t0 = System.monotonic_time(:microsecond)
    r = fun.()
    {(System.monotonic_time(:microsecond) - t0) / 1000, r}
  end

  defp collect(acc) do
    receive do
      {:stage, label, ms} -> collect([{label, ms} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
