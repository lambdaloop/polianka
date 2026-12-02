defmodule Polianka.Persist do
  @moduledoc """
  One API for edge state. Each kind is declared once in `kinds/0` (name, store, version, decode,
  encode, migrate, durability). A kind's key is the absolute path of the file it used to live in.

  Machine state (`store: :sqlite`) lives in `<data_dir>/edge_state.db` (`Polianka.Persist.Db`, one
  table per kind). The first `get/2` of a key that has no row reads the old file, writes the row and
  renames the file to `<name>.migrated-<date>` (kept, never deleted); a second read finds the row and
  does nothing. Files people or other programs read (`store: :file`) keep their path and bytes
  and are written atomically through `Polianka.EventStore.Fsync`.

  Durability: `:sync` commits before `put/3` returns (grants, requests, session state with its
  command dedupe set). `:coalesce` keeps the latest value per key and writes within 200 ms and on
  terminate, so the last 200 ms may be lost on a crash (each kind says why).

  `get/2` returns the decoded value or the kind's default. `put/3` encodes and writes. `update/3` is
  read, fun, write (the caller serialises). `delete/2`, `move/3` and `list/2` complete the API.
  """
  require Logger
  alias Polianka.EventStore.Fsync
  alias Polianka.Persist.Db

  defmodule Kind do
    @moduledoc false
    @enforce_keys [:name]
    defstruct [:name, :decode, :encode, :migrate, :glob, store: :sqlite, version: 1, durability: :sync, default: %{}]
  end

  @json_map &__MODULE__.decode_json_map/1

  @doc "Declared kinds."
  def kinds do
    [
      %Kind{name: :broker_grants},
      # coalesce: rewritten on every edit, the last 200 ms may be lost on a crash (re-derived by a scan)
      %Kind{name: :project_roots, durability: :coalesce},
      %Kind{name: :approval_modes, durability: :coalesce},
      # answered access/action cards whose grant the topic's root has not taken yet (Edge.Runtime.AccessIntents)
      %Kind{name: :access_intents},
      %Kind{name: :broker_request, default: nil, glob: "*.json"},
      # root and actions state go through Persist.Latest (its writer commits them); a lost last 200 ms is
      # re-derived from the event log at start
      %Kind{name: :root_state, durability: :coalesce},
      %Kind{name: :actions_state, durability: :coalesce},
      # a session's resume state and its command dedupe set: written before the session replies
      %Kind{name: :session_state, glob: "polianka-session.*.json"},
      # a watch hub's open wake commands: written before the command is queued, deleted on its final answer
      %Kind{name: :watch_wake, glob: "wake.*.json"},
      # the hub's free-keyed web state (session models, logins, seen markers): the row of web_settings.json
      %Kind{name: :hub_settings},
      # files people, other programs or a restart read in place keep their path and bytes (`store: :file`):
      # the sidebar's persisted side, a thread's themes and descriptions, the inbox's dismissed/snoozed map
      %Kind{name: :sidebar_pref, store: :file, decode: &__MODULE__.decode_term/1},
      %Kind{name: :thread_themes, store: :file, decode: &__MODULE__.decode_term/1},
      %Kind{name: :thread_desc, store: :file, decode: &__MODULE__.decode_term/1},
      %Kind{name: :inbox_human, store: :file},
      # the blob gc's pinned shas (a JSON list), the growth sampler's history (a list), the last restore drill
      %Kind{name: :blob_pins, store: :file, decode: &__MODULE__.decode_json/1, default: []},
      %Kind{name: :growth_history, store: :file, decode: &__MODULE__.decode_json/1, default: []},
      %Kind{name: :drill_result, store: :file},
      # a task's build state in its folder (`.polianka/build.json`)
      %Kind{name: :task_build, store: :file, decode: &__MODULE__.decode_json/1, default: nil},
      # a land's record (tools/worktree/land_jobs.ex): one JSON file per land, rewritten atomically at each step
      %Kind{name: :land_job, store: :file, default: nil},
      # jcode daemon run-dir files (lease, bin id, pid and start time, sandbox.json, relaunch note) and the
      # event store's `.lease`: small text a restart and other programs read, bytes kept as written
      %Kind{name: :run_file, store: :file, decode: &__MODULE__.decode_binary/1, default: nil}
    ]
    |> Kernel.++(:persistent_term.get({__MODULE__, :extra_kinds}, []))
    |> Enum.map(fn k -> %{k | decode: k.decode || @json_map, encode: k.encode || (&encode_json/1)} end)
  end

  @doc "The kind named `name`; raises when undeclared."
  def kind!(name),
    do: Enum.find(kinds(), &(&1.name == name)) || raise(ArgumentError, "unknown persist kind #{inspect(name)}")

  @doc false
  def decode_json_map(bin) do
    case JSON.decode(bin) do
      {:ok, %{} = m} -> {:ok, m}
      _ -> :error
    end
  end

  @doc false
  def decode_json(bin) do
    case JSON.decode(bin) do
      {:ok, v} -> {:ok, v}
      _ -> :error
    end
  end

  @doc false
  def decode_binary(bin), do: {:ok, bin}

  @doc false
  def decode_term(bin) do
    {:ok, :erlang.binary_to_term(bin, [:safe])}
  rescue
    ArgumentError -> :error
  end

  defp encode_json(v), do: JSON.encode!(v)

  @spec get(atom(), Path.t()) :: term()
  def get(kind, key) do
    k = kind!(kind)
    if k.store == :sqlite, do: get_db(k, key), else: get_file(k, key)
  end

  @doc """
  Like `get/2`, but a failed read of a sqlite-backed kind is `{:error, reason}` instead of the kind's
  default, so a caller that writes back what it read can refuse to overwrite the store with a default.
  """
  @spec get_checked(atom(), Path.t()) :: {:ok, term()} | {:error, term()}
  def get_checked(kind, key) do
    k = kind!(kind)

    with true <- k.store == :sqlite,
         {:error, e} <- Db.get(k.name, key) do
      Logger.error("persist read #{k.name} #{key} failed: #{inspect(e)}")
      {:error, e}
    else
      _ -> {:ok, get(kind, key)}
    end
  end

  defp get_db(k, key) do
    case Db.get(k.name, key) do
      {:ok, {v, body}} ->
        decode_db(k, v, body)

      :none ->
        migrate_file(k, key)

      {:error, e} ->
        Logger.error("persist read #{k.name} #{key} failed: #{inspect(e)}")
        k.default
    end
  end

  defp decode_db(k, v, body) do
    body = if v < k.version and k.migrate, do: k.migrate.(v, body), else: body

    case k.decode.(body) do
      {:ok, v} -> v
      _ -> k.default
    end
  end

  # first read of a key that has no row: move the old file into the db, keep it renamed
  defp migrate_file(k, key) do
    with {:ok, bin} <- File.read(key), {:ok, v} <- k.decode.(bin), :ok <- Db.put(k.name, key, 1, bin) do
      _ = File.rename(key, "#{key}.migrated-#{Date.utc_today()}")
      if 1 < k.version and k.migrate, do: decode_db(k, 1, bin), else: v
    else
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

  @spec put(atom(), Path.t(), term()) :: :ok | {:error, term()}
  def put(kind, key, value) do
    k = kind!(kind)
    bin = IO.iodata_to_binary(k.encode.(value))
    put_bytes(k, key, bin)
  end

  @doc "Write already encoded bytes for `kind` (the `Persist.Latest` writer uses this)."
  def put_bytes(kind, key, bin) when is_atom(kind), do: put_bytes(kind!(kind), key, bin)
  def put_bytes(%Kind{store: :file}, key, bin), do: file_write(key, bin)
  def put_bytes(%Kind{durability: :sync} = k, key, bin), do: db_write(k, key, bin)

  def put_bytes(k, key, bin) do
    case Db.put_async(k.name, key, k.version, bin) do
      {:error, e} -> {:error, e}
      _ -> :ok
    end
  end

  defp db_write(k, key, bin) do
    case Db.put(k.name, key, k.version, bin) do
      :ok ->
        :ok

      e ->
        Logger.error("persist db write #{k.name} failed: #{inspect(e)}")
        {:error, e}
    end
  end

  @doc "Apply `fun` to the stored value and write the result back: the new value, or `{:error, reason}`."
  @spec update(atom(), Path.t(), (term() -> term())) :: term() | {:error, term()}
  def update(kind, key, fun) do
    v = fun.(get(kind, key))

    case put(kind, key, v) do
      :ok -> v
      {:error, _} = e -> e
    end
  end

  @spec delete(atom(), Path.t()) :: :ok
  def delete(kind, key) do
    k = kind!(kind)
    if k.store == :sqlite, do: Db.delete(k.name, key)
    _ = File.rm(key)
    :ok
  end

  @doc "Move one key (a session's state follows it to a new home). The old key is removed."
  @spec move(atom(), Path.t(), Path.t()) :: :ok | :none | {:error, term()}
  def move(kind, from, to) do
    k = kind!(kind)

    case get(kind, from) do
      v when v == k.default ->
        :none

      v ->
        with :ok <- put(kind, to, v), do: delete(kind, from)
    end
  end

  @doc """
  Keys (paths) of `kind` directly in `dir`, sorted: rows in the db and files not migrated yet.
  Flat on purpose: every caller (broker requests, watch wake rows) keeps one directory per kind, so a key
  nested deeper is not part of that listing.
  """
  @spec list(atom(), Path.t()) :: [Path.t()]
  def list(kind, dir) do
    k = kind!(kind)
    files = if k.glob, do: Path.wildcard(Path.join(dir, k.glob)), else: []

    rows =
      case k.store == :sqlite && Db.list(k.name) do
        {:ok, keys} -> Enum.filter(keys, &(Path.dirname(&1) == dir and (is_nil(k.glob) or glob_match?(k.glob, &1))))
        _ -> []
      end

    Enum.sort(Enum.uniq(files ++ rows))
  end

  defp glob_match?(glob, key) do
    re = glob |> Regex.escape() |> String.replace("\\*", "[^/]*")
    Regex.match?(Regex.compile!("^" <> re <> "$"), Path.basename(key))
  end

  @doc "Like `put_bytes/3`, raising on failure (call sites that crash on a lost write)."
  def put_bytes!(kind, key, bin) do
    case put_bytes(kind, key, bin) do
      :ok -> :ok
      {:error, e} -> raise File.Error, reason: e, action: "write", path: key
    end
  end

  # a `store: :file` write: atomic (temp, fsync, rename), directory created
  defp file_write(path, bin), do: Fsync.write_atomic(path, IO.iodata_to_binary(bin))

  # ---- transitional: the raw writers that Polianka.Persist.Raw replaced. Code loaded before the upgrade (a running
  # Actions.Runner, an old Task) still calls them until it exits, so a hot load must not remove them in the same
  # release. Nothing in lib/ may call them (lint rule state_write): delete them one release after Raw has been live.

  @doc false
  def write_file(path, bin) do
    with :ok <- File.mkdir_p(Path.dirname(path)), do: Fsync.write_atomic(path, IO.iodata_to_binary(bin))
  end

  @doc false
  def write_file!(path, bin), do: File.write!(path, bin)
  @doc false
  def append(path, data) do
    with :ok <- File.mkdir_p(Path.dirname(path)), do: File.write(path, data, [:append])
  end

  @doc false
  def append!(path, data), do: File.write!(path, data, [:append])
  @doc false
  def write_plain(path, data), do: File.write(path, data)
  @doc false
  def write_plain!(path, data), do: File.write!(path, data)
  @doc false
  def rename(from, to), do: File.rename(from, to)
  @doc false
  def rename!(from, to), do: File.rename!(from, to)
end
