defmodule Polianka.HotLoad.Watch do
  @moduledoc """
  Post-load watch for scripts/hot-reload.sh: `start/2` installs a `:logger` handler that records error-level
  events (crash reports from gen_server/proc_lib/Task included) into a public ETS table for `seconds`, then
  removes itself. The script polls `verdict/1` (`Polianka.HotLoad.Decide.watch_verdict/4` over the recorded
  events plus its own /health probe) and restarts the node on `{:restart, reasons}`.
  """
  @handler :polianka_hot_load_watch
  @tab :polianka_hot_load_watch

  @doc "Start (or restart) the watch for `seconds`; `mods` are the modules just loaded."
  def start(seconds, mods) do
    stop()
    me = self()

    owner =
      spawn(fn ->
        :ets.new(@tab, [:named_table, :public, :duplicate_bag])
        :ets.insert(@tab, {:mods, mods})
        send(me, :ready)
        Process.send_after(self(), :stop, seconds * 1000 + 60_000)

        receive do
          :stop -> :ok
        end
      end)

    receive do
      :ready -> :ok
    after
      2_000 -> :ok
    end

    _ = owner
    :logger.add_handler(@handler, __MODULE__, %{level: :error, config: %{until: now() + seconds * 1000}})
    :ok
  end

  def stop do
    _ = :logger.remove_handler(@handler)
    if pid = :ets.info(@tab, :owner), do: if(is_pid(pid), do: Process.exit(pid, :kill))
    :ok
  rescue
    _ -> :ok
  end

  @doc "Recorded `{level, text}` events."
  def events do
    for {:ev, e} <- :ets.lookup(@tab, :ev), do: e
  rescue
    _ -> []
  end

  def verdict(health \\ :unknown) do
    mods = (for {:mods, m} <- safe_lookup(:mods), do: m) |> List.flatten()
    Polianka.HotLoad.Decide.watch_verdict(events(), health, mods)
  end

  defp safe_lookup(k) do
    :ets.lookup(@tab, k)
  rescue
    _ -> []
  end

  # ---------------------------------------------------------------- :logger handler callbacks

  def log(%{level: level} = ev, %{config: %{until: until}}) do
    if now() <= until do
      :ets.insert(@tab, {:ev, {level, String.slice(text(ev), 0, 4000)}})
    else
      spawn(fn -> :logger.remove_handler(@handler) end)
    end

    :ok
  rescue
    _ -> :ok
  end

  def log(_, _), do: :ok

  defp text(%{msg: msg, meta: meta}) do
    m =
      case msg do
        {:string, s} -> IO.chardata_to_string(s)
        {:report, r} -> inspect(r, limit: 50, printable_limit: 2000)
        {f, a} when is_list(a) -> :io_lib.format(f, a) |> IO.chardata_to_string()
        other -> inspect(other)
      end

    case meta do
      %{crash_reason: cr} -> m <> " crash_reason: " <> inspect(cr, limit: 50)
      _ -> m
    end
  rescue
    _ -> inspect(msg, limit: 50)
  end

  defp now, do: System.monotonic_time(:millisecond)
end
