defmodule Polianka.EdgeLink.Client.Cmds do
  @moduledoc """
  Command scheduling of `Polianka.EdgeLink.Client`: pick the next queued command that may start
  (one at a time per node, arrival order kept) and run it in a monitored worker process.
  """
  require Logger

  @max_cmds 16

  defp cmd_key(%{} = cmd), do: cmd["node"] || cmd["session"] || get_in(cmd, ["args", "session"]) || :global
  defp cmd_key(_), do: :global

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

    case next_cmd(:queue.to_list(st.cmd_q), running, [], MapSet.new(), false) do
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

  # the first queued command that may start now: its node is idle, no earlier queued command has the same
  # node (arrival order per node), and a node-less command waits for everything before it
  defp next_cmd([], _running, _skipped, _keys, _global), do: nil
  defp next_cmd(_q, running, _skipped, _keys, _global) when length(running) >= @max_cmds, do: nil

  defp next_cmd([{_id, cmd} = item | rest], running, skipped, keys, global) do
    key = cmd_key(cmd)

    blocked =
      global or key in running or (key == :global and (running != [] or skipped != [])) or MapSet.member?(keys, key) or
        :global in running

    if blocked do
      next_cmd(rest, running, [item | skipped], MapSet.put(keys, key), global or key == :global)
    else
      {item, key, Enum.reverse(skipped) ++ rest}
    end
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
