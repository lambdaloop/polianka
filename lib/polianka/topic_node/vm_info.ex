defmodule Polianka.TopicNode.VmInfo do
  @moduledoc """
  Memory breakdown of the node's VM for the `status` verb: what the BEAM reports (`:erlang.memory/0`) next to the OS
  resident size, so the gap between them (allocator slack, mapped files) is visible. Used by the C5 gate to see which
  part of an idle node dominates its RSS.
  """

  @mb 1_048_576

  @doc "A JSON-ready map of sizes in MB and counts."
  def snapshot do
    mem = :erlang.memory()

    %{
      "memory_mb" => Map.new(mem, fn {k, v} -> {to_string(k), mb(v)} end),
      "os_rss_mb" => proc_status("VmRSS"),
      "os_data_mb" => proc_status("VmData"),
      "processes" => :erlang.system_info(:process_count),
      "ets_tables" => length(:ets.all()),
      "ets_top" => ets_top(5),
      "modules_loaded" => length(:code.all_loaded()),
      "apps" => Enum.map(Application.started_applications(), fn {app, _, _} -> to_string(app) end) |> Enum.sort(),
      "schedulers" => :erlang.system_info(:schedulers),
      "dirty_cpu" => :erlang.system_info(:dirty_cpu_schedulers)
    }
  end

  defp mb(bytes), do: Float.round(bytes / @mb, 1)

  defp ets_top(n) do
    word = :erlang.system_info(:wordsize)

    :ets.all()
    |> Enum.map(fn t -> {t, :ets.info(t, :memory)} end)
    |> Enum.filter(fn {_, m} -> is_integer(m) end)
    |> Enum.sort_by(fn {_, m} -> -m end)
    |> Enum.take(n)
    |> Enum.map(fn {t, m} -> %{"table" => inspect(:ets.info(t, :name)), "mb" => mb(m * word)} end)
  end

  defp proc_status(key) do
    with {:ok, text} <- File.read("/proc/self/status"),
         [_, kb] <- Regex.run(~r/^#{key}:\s+(\d+)\s+kB/m, text) do
      Float.round(String.to_integer(kb) / 1024, 1)
    else
      _ -> nil
    end
  end
end
