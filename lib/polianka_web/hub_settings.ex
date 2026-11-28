defmodule PoliankaWeb.HubSettings do
  @moduledoc """
  Hub-wide web state that is not derived from the event log (TS hub `meta` keys): session model defaults, account
  overrides, seen markers, web prefs. A free-keyed map, so it is not a typed config key: the typed settings go through
  `Polianka.Config.write_user/2` (the settings page rows). This map is the Persist kind `:hub_settings` (one row in
  `edge_state.db`, written under a `:global` lock). It no longer owns a file: the first read of a hub that still has
  `<data_dir>/web_settings.json` moves it into the row (Persist renames the file to `.migrated-<date>`). A legacy file
  that does not decode is kept aside and the `.last-good` copy it left is used instead.
  """
  alias Polianka.Persist.Raw

  require Logger
  alias Polianka.Persist
  alias Polianka.Persist.Db

  @kind :hub_settings

  @doc "The key of the Persist row: the path of the file the map used to live in."
  def path do
    Polianka.Config.module_opts(__MODULE__)[:path] ||
      Path.join(Polianka.Config.get(:data_dir), "web_settings.json")
  end

  @spec all() :: map
  def all do
    case load(path()) do
      {:ok, m} -> m
      {:error, _} -> last_good()
    end
  end

  # No row and no legacy file is an empty settings map; an unreadable store or an undecodable legacy file is an
  # error (never `%{}`, which the next write would persist over every other setting).
  defp load(p) do
    case Db.get(@kind, p) do
      {:ok, _} -> {:ok, Persist.get(@kind, p)}
      :none -> load_legacy(p)
      {:error, why} -> {:error, {:read, why}}
    end
  end

  defp load_legacy(p) do
    case File.read(p) do
      {:ok, b} ->
        case Persist.decode_json_map(b) do
          {:ok, _} -> {:ok, Persist.get(@kind, p)}
          :error -> {:error, {:decode, b}}
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, why} ->
        {:error, {:read, why}}
    end
  end

  defp good_path, do: path() <> ".last-good"

  defp last_good do
    with {:ok, b} <- File.read(good_path()), {:ok, m} <- Persist.decode_json_map(b) do
      m
    else
      _ -> %{}
    end
  end

  # Corrupt legacy file: move it aside (kept for inspection) and continue from the last good copy.
  # With no last good copy, refuse to write (raise) rather than wipe every setting.
  defp recover!(p, why) do
    aside = p <> ".corrupt-#{System.os_time(:second)}"
    Logger.error("HubSettings: #{p} unusable (#{inspect(why)}); keeping it as #{aside}")

    case last_good() do
      m when map_size(m) > 0 ->
        # A failed write is not a crash here: the last good map is what this change builds on, the unusable file stays
        # where it is (nothing was moved into the row yet) and the next change recovers it again
        case Persist.put(@kind, p, m) do
          :ok ->
            Raw.rename(:quarantine, p, aside)

          {:error, e} ->
            Logger.error(
              "HubSettings: last good settings not written to the store (#{inspect(e)}); will retry on the next change"
            )
        end

        m

      _ ->
        Raw.copy(:quarantine, p, aside)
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
          {:error, {:read, e}} -> raise "HubSettings: #{p} not readable (#{inspect(e)}); nothing written"
          {:error, why} -> recover!(p, why)
        end

      v = fun.(Map.get(m, key, default))
      m = if v == nil, do: Map.delete(m, key), else: Map.put(m, key, v)

      case Persist.put(@kind, p, m) do
        :ok -> v
        {:error, e} -> raise "HubSettings: #{p} not written: #{inspect(e)}"
      end
    end)
  end
end
