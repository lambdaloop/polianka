defmodule Polianka.Persist do
  @moduledoc """
  One API for edge state files. Each kind is declared once in `kinds/0` (name, store, version,
  decode, encode, durability). Part 1 is a wrap: the `:file` store keeps today's paths and bytes
  (JSON, atomic rename plus fsync through `Polianka.EventStore.Fsync`). A file kind's key is the
  absolute path of its file.

  `get/2` returns the decoded value or the kind's default when the file is missing or unreadable.
  `put/3` encodes and writes atomically. `update/3` is read, fun, write (the caller serialises).
  `delete/2` removes the file. `list/1` lists the keys of a kind that live in one directory.
  """
  require Logger
  alias Polianka.EventStore.Fsync
  alias Polianka.Persist.Db

  defmodule Kind do
    @moduledoc false
    @enforce_keys [:name]
    defstruct [:name, store: :file, version: 1, durability: :sync, default: %{}, glob: nil, decode: nil, encode: nil]
  end

  @json_map &__MODULE__.decode_json_map/1

  @doc "Declared kinds."
  def kinds do
    [
      %Kind{name: :broker_grants, default: %{}},
      # coalesce: rewritten on every edit, the last 200 ms may be lost on a crash (re-derived by a scan)
      %Kind{name: :project_roots, default: %{}, durability: :coalesce},
      %Kind{name: :broker_request, default: nil, glob: "*.json"},
      # root and actions state: written by Persist.Latest (coalesced), read at start
      %Kind{name: :root_state, default: %{}, durability: :coalesce},
      %Kind{name: :actions_state, default: %{}, durability: :coalesce}
    ]
    |> Enum.map(fn k -> %{k | decode: k.decode || @json_map, encode: k.encode || (&encode_json/1)} end)
  end

  @doc "The kind named `name`; raises when undeclared."
  def kind!(name), do: Enum.find(kinds(), &(&1.name == name)) || raise(ArgumentError, "unknown persist kind #{inspect(name)}")

  @doc false
  def decode_json_map(bin) do
    case JSON.decode(bin) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> :error
    end
  end

  defp encode_json(v), do: JSON.encode!(v)

  @doc """
  Is the `edge_state.db` store switched on for `kind`? Flag `persist_<kind>_db` (dual-write day):
  on = writes go to the file and the db, reads come from the db (file when the db has no row) and
  a difference between the two is logged.
  """
  def db?(kind), do: Polianka.Flags.on?("_persist", flag(kind))

  @doc "The flag atom for `kind`."
  def flag(:broker_grants), do: :persist_broker_grants_db
  def flag(:project_roots), do: :persist_project_roots_db
  def flag(:broker_request), do: :persist_broker_request_db
  def flag(:root_state), do: :persist_root_state_db
  def flag(:actions_state), do: :persist_actions_state_db
  def flag(kind), do: raise(ArgumentError, "unknown persist kind #{inspect(kind)}")

  @spec get(atom(), Path.t()) :: term()
  def get(kind, key) do
    k = kind!(kind)
    if db?(kind), do: get_db(k, key), else: get_file(k, key)
  end

  defp get_db(k, key) do
    file = get_file(k, key)

    case Db.get(k.name, key) do
      {:ok, {_v, body}} ->
        v = decode_db(k, body)
        _ = Polianka.Persist.Parity.report(:persist, {k.name, key}, file, v)
        v

      _ ->
        file
    end
  end

  defp decode_db(k, body) do
    case k.decode.(body) do
      {:ok, v} -> v
      _ -> k.default
    end
  end

  defp get_file(k, key) do
    with {:ok, b} <- File.read(key), {:ok, v} <- k.decode.(b) do
      v
    else
      _ -> k.default
    end
  end

  @spec put(atom(), Path.t(), term()) :: :ok
  def put(kind, key, value) do
    k = kind!(kind)
    File.mkdir_p!(Path.dirname(key))
    bin = IO.iodata_to_binary(k.encode.(value))
    :ok = Fsync.write_atomic(key, bin)
    if db?(kind), do: put_db(k, key, bin)
    :ok
  end

  @doc false
  def put_db_async(kind, key, bin) do
    k = kind!(kind)
    Db.put_async(k.name, key, k.version, bin)
  end

  defp put_db(%Kind{durability: :sync} = k, key, bin) do
    case Db.put(k.name, key, k.version, bin) do
      :ok -> :ok
      e -> Logger.error("persist db write #{k.name} failed: #{inspect(e)}")
    end
  end

  defp put_db(k, key, bin), do: Db.put_async(k.name, key, k.version, bin)

  @doc """
  Move one file kind's row into the db and rename the file to `<name>.migrated-<date>` (kept).
  Idempotent: a missing file does nothing, an existing row is not overwritten. Not called at boot
  until the kind's db flag has soaked.
  """
  @spec migrate(atom(), Path.t(), Date.t()) :: :ok | :skip
  def migrate(kind, key, today \\ Date.utc_today()) do
    k = kind!(kind)

    with {:ok, bin} <- File.read(key), {:ok, _} <- k.decode.(bin) do
      if Db.get(k.name, key) == :none, do: :ok = Db.put(k.name, key, k.version, bin)
      File.rename(key, "#{key}.migrated-#{today}")
      :ok
    else
      _ -> :skip
    end
  end

  @spec update(atom(), Path.t(), (term() -> term())) :: term()
  def update(kind, key, fun) do
    v = fun.(get(kind, key))
    :ok = put(kind, key, v)
    v
  end

  @spec delete(atom(), Path.t()) :: :ok
  def delete(kind, key) do
    _ = kind!(kind)
    _ = File.rm(key)
    if db?(kind), do: Db.delete(kind, key)
    :ok
  end

  @doc "Keys (paths) of `kind` in `dir`, sorted."
  @spec list(atom(), Path.t()) :: [Path.t()]
  def list(kind, dir) do
    k = kind!(kind)
    if k.glob, do: Path.wildcard(Path.join(dir, k.glob)) |> Enum.sort(), else: []
  end
end
