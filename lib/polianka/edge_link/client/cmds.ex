defmodule Polianka.EdgeLink.Client.Cmds do
  @moduledoc """
  Command scheduling of `Polianka.EdgeLink.Client`: pick the next queued command that may start
  (rules in `EdgeLink.CmdSched`: one at a time per node, other topics side by side) and run it in a
  monitored worker process.
  """
  require Logger
  alias Polianka.EdgeLink.CmdSched

  @max_cmds 16

  # a hot-loaded client still holds the old state shape (nil, or one {id, pid, ref}): read it as the map
  def norm_run(%{cmd_run: run} = st) when is_map(run), do: st

  def norm_run(%{cmd_run: run} = st) do
    case Polianka.Boundary.EdgeRun.parse_cmd_run(run) do
      {:ok, m} ->
        %{st | cmd_run: m}

      {:error, why} ->
        Polianka.Boundary.rejected(:edge_cmd_run, run, why)
        %{st | cmd_run: %{}}
    end
  end

  def run_cmd(st) do
    st = norm_run(st)
    running = for {_, {_, _, k}} <- st.cmd_run, do: k

    case CmdSched.next(:queue.to_list(st.cmd_q), running, @max_cmds) do
      nil ->
        st

      {{id, cmd}, key, rest} ->
        parent = self()
        h = handler(st)

        {pid, ref} =
          spawn_monitor(fn ->
            r =
              try do
                %{"status" => "applied", "result" => json_safe(h.(cmd))}
              rescue
                e -> %{"status" => "failed", "result" => Exception.message(e)}
              catch
                k, v -> %{"status" => "failed", "result" => "#{k}: #{inspect(v)}"}
              end

            send(parent, {:cmd_done, id, r})
          end)

        watchdog(parent, id, pid)
        run_cmd(%{st | cmd_q: :queue.from_list(rest), cmd_run: Map.put(st.cmd_run, ref, {id, pid, key})})
    end
  end

  # A hung handler would hold its node forever and, with 16 of them, every command: after the
  # configured time the command is answered failed and its worker killed. The watchdog ends with
  # the worker, so a command that finishes in time leaves nothing behind.
  defp watchdog(parent, id, pid) do
    ms = Polianka.Config.get(:edge_cmd_timeout_ms)

    Task.Supervisor.start_child(Polianka.Tasks, fn ->
      mon = Process.monitor(pid)

      receive do
        {:DOWN, ^mon, :process, _, _} -> :ok
      after
        ms ->
          send(parent, {:cmd_done, id, %{"status" => "failed", "result" => "timed out after #{ms} ms"}})
          Process.exit(pid, :kill)
      end
    end)
  end

  defp handler(st),
    do:
      st.o[:command_handler] ||
        fn c ->
          Logger.info("edge command (no handler): #{inspect(c)}")
          nil
        end

  defp json_safe(v) do
    JSON.encode!(v)
    v
  rescue
    _ -> inspect(v)
  end
end
