defmodule Polianka.TopicNode.Boot do
  @moduledoc """
  What a topic node checks and prepares before it starts any process.

  `preflight/1` only looks: the topic id is a safe directory name, the topics dir is on local disk,
  the cli.sock path fits a unix socket address, and the topic.db (when there is one) was not written
  by a newer schema than this release knows. `prepare/1` then creates the topic's directory and
  opens `topic.db` as the topic's event store. `smoke/2` is the read-only boot for the migration
  window: it opens nothing for writing, starts no session and appends no event.

  A refusal is `{:error, reason}`; `refuse/2` logs it and, when `cfg[:halt]` is true, exits the VM
  with status 78 so the launcher sees the node did not start. A newer schema tells the user to update
  (`update: rerun pjcode`), because an old release must never write a newer topic.db.
  """
  require Logger

  alias Exqlite.Sqlite3
  alias Polianka.EventStore
  alias Polianka.EventStore.Sql
  alias Polianka.Flags
  alias Polianka.Persist.Raw
  alias Polianka.Topic.Store
  alias Polianka.TopicNode.Paths

  @exit_status 78
  @default_topics_dir "/nvme1/karashchukl/polianka-data/topics"

  @doc "The node's settings: the `:topic_node` app env, overridden by `opts`, with defaults filled in."
  @spec config(keyword()) :: keyword()
  def config(opts \\ []) do
    :polianka
    |> Application.get_env(:topic_node, [])
    |> Keyword.merge(opts)
    |> Keyword.put_new(:topics_dir, @default_topics_dir)
    |> Keyword.put_new(:mode, :normal)
    |> Keyword.put_new(:halt, false)
  end

  @doc "The file layout for this node's topic."
  @spec paths(keyword()) :: Paths.layout()
  def paths(cfg), do: Paths.layout(cfg[:topics_dir], cfg[:id])

  @doc "Check everything that can be checked without writing: `:ok` or `{:error, reason}`."
  @spec preflight(keyword()) :: :ok | {:error, term()}
  def preflight(cfg) do
    id = cfg[:id]

    with :ok <- check_id(id),
         :ok <- check_disk(cfg),
         p = paths(cfg),
         :ok <- check_sock(p) do
      check_schema(p)
    end
  end

  defp check_id(id), do: if(Paths.valid_id?(id), do: :ok, else: {:error, {:bad_topic_id, id}})

  defp check_disk(cfg) do
    case cfg[:mounts] do
      nil -> Paths.check_local_disk(cfg[:topics_dir])
      text -> Paths.check_local_disk(cfg[:topics_dir], text)
    end
  end

  defp check_sock(p), do: if(Paths.sock_ok?(p.cli_sock), do: :ok, else: {:error, {:sock_path_too_long, p.cli_sock}})

  # a topic.db written by a newer release is refused; a missing file or table is a new topic
  defp check_schema(p) do
    mine = Store.schema_version()

    case stored_schema(p.topic_db) do
      v when is_integer(v) and v > mine -> {:error, {:schema_newer, v, mine}}
      _ -> :ok
    end
  end

  @doc "The `schema_version` stored in a topic.db (read-only), or nil when the file or the value is absent."
  @spec stored_schema(Path.t()) :: integer() | nil
  def stored_schema(path) do
    with true <- File.regular?(path),
         {:ok, db} <- Sqlite3.open(path, mode: :readonly) do
      try do
        case Sql.all(db, "SELECT v FROM meta WHERE k = 'schema_version'", []) do
          {:ok, [[v | _] | _]} -> to_int(v)
          _ -> nil
        end
      after
        Sqlite3.close(db)
      end
    else
      _ -> nil
    end
  end

  defp to_int(v) when is_integer(v), do: v

  defp to_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp to_int(_), do: nil

  @doc """
  Preflight, then (normal mode) create the topic directory, open `topic.db` as this topic's event
  store, record the schema version and topic id, and turn `strict_no_autostart` on for the topic.
  Smoke mode creates nothing and opens nothing.
  """
  @spec prepare(keyword()) :: :ok | {:error, term()}
  def prepare(cfg) do
    with :ok <- preflight(cfg) do
      if cfg[:mode] == :smoke, do: :ok, else: open(cfg)
    end
  end

  defp open(cfg) do
    id = cfg[:id]
    p = paths(cfg)

    with :ok <- make_dir(p.dir),
         {:ok, store} <- Store.open_file(id, cfg[:topics_dir], path: p.topic_db, blobs_dir: p.blobs),
         :ok <- put_new_meta(store, "schema_version", Integer.to_string(Store.schema_version())),
         :ok <- put_new_meta(store, "topic_id", id) do
      Flags.put_local(:strict_no_autostart, id, true)
      if cfg[:locks], do: Flags.put_local(:topic_node_locks, id, true)
      :ok
    end
  end

  defp make_dir(dir) do
    with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
  end

  defp put_new_meta(store, k, v) do
    case EventStore.meta_get(store, k) do
      {:ok, nil} -> EventStore.meta_put(store, k, v)
      {:ok, _} -> :ok
      e -> e
    end
  end

  @doc "Log a refusal; with `halt: true` exit the VM with status 78, otherwise return the error."
  @spec refuse(keyword(), term()) :: {:error, term()}
  def refuse(cfg, reason) do
    Logger.error("topic node #{cfg[:id]}: not starting: #{message(reason)}")
    if cfg[:halt], do: System.halt(@exit_status)
    {:error, reason}
  end

  @doc "The one-line text a refusal gives the user."
  @spec message(term()) :: String.t()
  def message({:schema_newer, v, mine}),
    do: "topic.db schema #{v} is newer than this release's #{mine}: update: rerun pjcode"

  def message({:remote_fs, type, mount}), do: "topics dir is on #{type} (#{mount}): a topic node needs local disk"
  def message({:bad_topic_id, id}), do: "bad topic id #{inspect(id)}"
  def message({:sock_path_too_long, path}), do: "cli.sock path too long (#{byte_size(path)} bytes): #{path}"
  def message(other), do: inspect(other)

  @doc """
  The read-only smoke boot: read the head and ack positions and the schema from `topic.db` without
  opening it for writing, and write `smoke/result.json` (the only file smoke mode creates).
  """
  @spec smoke(keyword(), Paths.layout()) :: {:ok, map()} | {:error, term()}
  def smoke(cfg, p) do
    id = cfg[:id]

    with true <- File.regular?(p.topic_db) || {:error, {:no_topic_db, p.topic_db}},
         {:ok, db} <- Sqlite3.open(p.topic_db, mode: :readonly) do
      try do
        res = %{
          "topic" => id,
          "mode" => "smoke",
          "head_seq" => scalar(db, "SELECT coalesce(max(seq), 0) FROM events WHERE topic = ?1", [id]) || 0,
          "acked_seq" => to_int(scalar(db, "SELECT v FROM meta WHERE k = 'hub_acked_seq'", [])) || 0,
          "schema_version" => to_int(scalar(db, "SELECT v FROM meta WHERE k = 'schema_version'", [])),
          "release" => cfg[:release_sha]
        }

        write_result(p, res)
        {:ok, res}
      after
        Sqlite3.close(db)
      end
    end
  end

  defp scalar(db, sql, params) do
    case Sql.all(db, sql, params) do
      {:ok, [[v | _] | _]} -> v
      _ -> nil
    end
  end

  defp write_result(p, res) do
    File.mkdir_p!(p.smoke)
    Raw.write_atomic(:marker, Path.join(p.smoke, "result.json"), JSON.encode!(res))
  end
end
