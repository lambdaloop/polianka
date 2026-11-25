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
  alias Polianka.EventStore.Fsync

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
      %Kind{name: :project_roots, default: %{}},
      %Kind{name: :broker_request, default: nil, glob: "*.json"}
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

  @spec get(atom(), Path.t()) :: term()
  def get(kind, key) do
    k = kind!(kind)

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
    :ok = Fsync.write_atomic(key, IO.iodata_to_binary(k.encode.(value)))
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
    :ok
  end

  @doc "Keys (paths) of `kind` in `dir`, sorted."
  @spec list(atom(), Path.t()) :: [Path.t()]
  def list(kind, dir) do
    k = kind!(kind)
    if k.glob, do: Path.wildcard(Path.join(dir, k.glob)) |> Enum.sort(), else: []
  end
end
