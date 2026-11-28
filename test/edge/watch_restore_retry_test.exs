defmodule Polianka.Edge.WatchRestoreRetryTest do
  @moduledoc "Watches carried over at boot are read again while the topic still replays, never dropped."
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Polianka.Edge.Runtime
  alias Polianka.Edge.Runtime.Hosts
  alias Polianka.Watches
  alias Polianka.Watches.Core

  defmodule FakeSession do
    @moduledoc false
    def send_message(_id, _text), do: :ok
    def answer(_id, _text), do: {:error, :no_question}
    def request(_id, _body), do: :ok
    def resume(_id), do: :ok
    def info(_id), do: %{status: :idle}
  end

  setup do
    Application.put_env(:polianka, :watch_restore_retry_ms, 20)
    on_exit(fn -> Application.delete_env(:polianka, :watch_restore_retry_ms) end)
    :ok
  end

  test "rows that time out while the topic replays are read again and the watch runs" do
    root = Path.join(System.tmp_dir!(), "pe-wrr-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "repo/.pi"))
    on_exit(fn -> File.rm_rf(root) end)
    me = self()
    topic = "tw#{System.unique_integer([:positive])}"

    spec =
      Core.normalize(
        %{
          "name" => "job",
          "check" => "squeue",
          "done_when" => %{"regex" => "DONE"},
          "wake" => "look",
          "every" => "60s"
        },
        min_every: 1
      )

    row = %{
      "id" => "w_old",
      "name" => "job",
      "owner" => "m-#{topic}",
      "spec" => JSON.encode!(spec),
      "state" => "armed",
      "created_at" => Core.iso(System.system_time(:millisecond))
    }

    {:ok, tries} = Agent.start_link(fn -> 0 end)

    rows = fn
      "watches" ->
        n = Agent.get_and_update(tries, &{&1 + 1, &1 + 1})
        if n < 3, do: {:error, :timeout}, else: [row]

      _ ->
        []
    end

    run = fn _cmd, _cwd, _t, _env ->
      send(me, :checked)
      %{exit: 0, stdout: "RUNNING", stderr: "", ms: 1, error: false}
    end

    opts = [
      name: :"rt#{System.unique_integer([:positive])}",
      root: root,
      edge: "e1",
      repo: Path.join(root, "repo"),
      start: fn o ->
        send(me, {:start, o[:id]})
        {:ok, self()}
      end,
      stop: fn _ -> :ok end,
      session: FakeSession,
      publish: fn _, _, _ -> :ok end,
      watch_rows: rows,
      host_opts: [watch_cfg: %{run: run, batch_ms: 20, min_every: 1}],
      jobs_opts: [jcode_home: root, tmpdir: root, resync_ms: 600_000, tail_ms: 600_000]
    ]

    log =
      capture_log(fn ->
        start_supervised!({Runtime, opts}, id: opts[:name])
        Polianka.TestLease.hold(opts[:name], [topic])

        Runtime.handle(opts[:name], %{"op" => "spawn", "session" => "m-#{topic}", "topic" => topic, "role" => "manager"})

        assert_receive {:start, _}, 2_000
        wait(fn -> (hub = Hosts.watches(topic)) && Watches.get(hub, "job") end)
        # restored with next_at within a few seconds: it checks right away, not at its old schedule
        assert_receive :checked, 8_000
      end)

    assert Agent.get(tries, & &1) == 3
    # capture_log sees every process's log, and another test's leftover runtime may log the same warning
    refute log =~ "watches for #{topic} never restored"
    assert %{started: 1} = Watches.carryover(Hosts.watches(topic))
  end

  defp wait(f, n \\ 200) do
    cond do
      f.() ->
        :ok

      n == 0 ->
        flunk("timed out")

      true ->
        Process.sleep(20)
        wait(f, n - 1)
    end
  end
end
