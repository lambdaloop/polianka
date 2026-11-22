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

  @spec all() :: map
  def all do
    with {:ok, b} <- File.read(path()), {:ok, %{} = m} <- JSON.decode(b) do
      m
    else
      _ -> %{}
    end
  end

  def get(key, default \\ nil), do: Map.get(all(), key, default)

  def put(key, value), do: update(key, nil, fn _ -> value end)

  @doc "Atomically replace `key` with `fun.(current || default)`; returns the new value."
  def update(key, default, fun) do
    :global.trans({__MODULE__, :write}, fn ->
      m = all()
      v = fun.(Map.get(m, key, default))
      m = if v == nil, do: Map.delete(m, key), else: Map.put(m, key, v)
      p = path()
      File.mkdir_p!(Path.dirname(p))
      tmp = p <> ".tmp#{System.unique_integer([:positive])}"
      File.write!(tmp, JSON.encode!(m))
      File.chmod(tmp, 0o600)
      File.rename!(tmp, p)
      v
    end)
  end
end
