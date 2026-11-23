defmodule PoliankaWeb.InboxLive.Human do
  @moduledoc """
  Lili's own inbox state (TS inbox_human: dismissed_at / snoozed_until), kept outside the event log because it is
  per-human UI state, not topic history. One JSON file `<data_dir>/inbox_human.json`: `%{iid => %{"dismissed_at" => s,
  "snoozed_until" => s}}` (unix seconds). Entries older than 30 days are pruned on write.
  """

  @keep 30 * 86_400

  def path,
    do: Application.get_env(:polianka, :inbox_human_path) ||
          Path.join(Application.get_env(:polianka, :data_dir, Path.expand("var/data")), "inbox_human.json")

  @spec all() :: map
  def all do
    with {:ok, b} <- File.read(path()), {:ok, m} when is_map(m) <- JSON.decode(b), do: m, else: (_ -> %{})
  end

  def dismiss(iid), do: put(iid, %{"dismissed_at" => now()})
  def snooze(iid, until) when is_integer(until), do: put(iid, %{"snoozed_until" => until})

  @doc "Hidden from Lili now: dismissed, or snoozed into the future."
  @spec hidden?(map, String.t(), integer) :: boolean
  def hidden?(m, iid, now \\ now()) do
    case m[iid] do
      %{"dismissed_at" => d} when is_integer(d) -> true
      %{"snoozed_until" => u} when is_integer(u) -> u > now
      _ -> false
    end
  end

  defp put(iid, v) do
    :global.trans({__MODULE__, self()}, fn ->
      t = now()
      m = all() |> Map.update(iid, v, &Map.merge(&1, v)) |> Map.reject(fn {_, e} -> stamp(e) < t - @keep end)
      p = path()
      File.mkdir_p!(Path.dirname(p))
      tmp = p <> ".tmp"
      File.write!(tmp, JSON.encode!(m))
      File.rename!(tmp, p)
      :ok
    end)
  end

  defp stamp(e) when is_map(e), do: max(e["dismissed_at"] || 0, e["snoozed_until"] || 0)
  defp stamp(_), do: 0
  defp now, do: System.os_time(:second)
end
