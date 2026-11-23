defmodule PoliankaWeb.HubSettings do
  @moduledoc """
  Hub-wide web settings that are not derived from the event log (TS hub `meta` keys): session model
  defaults, account overrides, web prefs. One JSON file `<data_dir>/web_settings.json` (mode 0600),
  written atomically under a `:global` lock. Reads are a file read (small, a few KB).
  """

  def path do
    Application.get_env(:polianka, __MODULE__, [])[:path] ||
      Path.join(Application.get_env(:polianka, :data_dir, Path.expand("var/data")), "web_settings.json")
  end

  require Logger

  @spec all() :: map
  def all do
    case load(path()) do
      {:ok, m} -> m
      {:error, _} -> last_good()
    end
  end

  # A missing file is an empty settings map; an unreadable or undecodable file is an error (never `%{}`,
  # which the next write would persist over every other setting).
  defp load(p) do
    case File.read(p) do
      {:ok, b} ->
        case JSON.decode(b) do
          {:ok, %{} = m} -> {:ok, m}
          other -> {:error, {:decode, other}}
        end

      {:error, :enoent} -> {:ok, %{}}
      {:error, why} -> {:error, {:read, why}}
    end
  end

  defp good_path, do: path() <> ".last-good"

  defp last_good do
    case load(good_path()) do
      {:ok, m} -> m
      _ -> %{}
    end
  end

  # Corrupt current file: move it aside (kept for inspection) and continue from the last good copy.
  # With no last good copy, refuse to write (raise) rather than wipe every setting.
  defp recover!(p, why) do
    aside = p <> ".corrupt-#{System.os_time(:second)}"
    Logger.error("HubSettings: #{p} unusable (#{inspect(why)}); keeping it as #{aside}")

    case load(good_path()) do
      {:ok, m} when map_size(m) > 0 ->
        File.rename(p, aside)
        m

      _ ->
        File.cp(p, aside)
        raise "HubSettings: #{p} is unusable (#{inspect(why)}) and there is no last good copy; fix or remove it"
    end
  end

  def get(key, default \\ nil), do: Map.get(all(), key, default)

  def put(key, value), do: update(key, nil, fn _ -> value end)

  @doc "Atomically replace `key` with `fun.(current || default)`; returns the new value."
  def update(key, default, fun) do
    # The requester id must be unique per caller: :global lets holders with the same id share a lock.
    :global.trans({__MODULE__, self()}, fn ->
      p = path()

      m =
        case load(p) do
          {:ok, m} -> m
          {:error, why} -> recover!(p, why)
        end

      v = fun.(Map.get(m, key, default))
      m = if v == nil, do: Map.delete(m, key), else: Map.put(m, key, v)
      File.mkdir_p!(Path.dirname(p))
      tmp = p <> ".tmp#{System.unique_integer([:positive])}"
      File.write!(tmp, JSON.encode!(m))
      File.chmod(tmp, 0o600)
      File.rename!(tmp, p)
      File.cp(p, good_path())
      File.chmod(good_path(), 0o600)
      v
    end)
  end
end
