defmodule PoliankaWeb.Read.Hub do
  @moduledoc """
  Hub pages reads (workstations, pairing, archive, about) behind `PoliankaWeb.Read`.
  """
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.Topics

  # ------------------------------------------------------------------ hub pages lane (settings, pair, archive, api)

  @doc "Workstations (host tokens): the writable ext_hosts.db rows plus hub.db aliases it does not override."
  @spec workstations() :: PoliankaWeb.Read.result([map])
  def workstations do
    p = PoliankaWeb.ExtHttp.HostStore.path()
    _ = PoliankaWeb.ExtHttp.HostStore.check("__probe__")

    rows =
      with true <- File.exists?(p),
           {:ok, db} <- Exqlite.Sqlite3.open(p, mode: :readonly) do
        try do
          {:ok, st} =
            Exqlite.Sqlite3.prepare(db, "SELECT alias, hostname, created_at, revoked_at FROM hosts ORDER BY alias")

          {:ok, rs} = Exqlite.Sqlite3.fetch_all(db, st)
          Exqlite.Sqlite3.release(db, st)

          Enum.map(rs, fn [a, h, c, r] ->
            %{"alias" => a, "hostname" => h, "created_at" => c, "revoked_at" => r, "source" => "paired"}
          end)
        after
          Exqlite.Sqlite3.close(db)
        end
      else
        _ -> []
      end

    have = MapSet.new(rows, & &1["alias"])

    legacy =
      Polianka.Topic.HostAuth.hosts()
      |> Map.values()
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(have, &1))
      |> Enum.map(&%{"alias" => &1, "hostname" => nil, "created_at" => nil, "revoked_at" => nil, "source" => "hub.db"})

    {:ok, Enum.sort_by(rows ++ legacy, & &1["alias"])}
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "Pending pairing requests (newest first)."
  def pairings_pending, do: {:ok, PoliankaWeb.ExtHttp.HostStore.pending()}

  @doc "The latest pairing request for a code (nil when unknown)."
  def pairing(code), do: {:ok, PoliankaWeb.ExtHttp.HostStore.find(code)}

  @doc "Archived topics (summaries), for the archive page."
  def archived_topics(opts \\ []) do
    with {:ok, ts} <- Topics.topics(opts), do: {:ok, Enum.filter(ts, & &1.archived)}
  end

  @doc "One topic's projection row (string keys), including `settings`."
  def topic_settings_row(tid, opts \\ []) do
    with {:ok, ts} <- Read.table(tid, "topics", opts) do
      case Enum.find(ts, &(&1["id"] == tid)) do
        nil -> {:error, :not_found}
        r -> {:ok, r}
      end
    end
  end

  @doc "About: core.db size and the newest backup (file stats only, never opens core.db)."
  def about do
    data = Polianka.Config.get(:data_dir)
    bdir = Polianka.Config.get(:backup_dir)
    db = Path.join(data, "core.db")

    size =
      Enum.reduce([db, db <> "-wal"], 0, fn f, acc ->
        case File.stat(f) do
          {:ok, %{size: s}} -> acc + s
          _ -> acc
        end
      end)

    last =
      case File.ls(bdir) do
        {:ok, fs} ->
          fs
          |> Enum.map(&Path.join(bdir, &1))
          |> Enum.flat_map(fn f ->
            case File.stat(f, time: :posix) do
              {:ok, %{type: :regular, mtime: m}} -> [{m, f}]
              _ -> []
            end
          end)
          |> Enum.max(fn -> nil end)

        _ ->
          nil
      end

    {:ok,
     %{
       db_path: db,
       db_bytes: size,
       backups_dir: bdir,
       last_backup: last && %{path: elem(last, 1), at: DateTime.from_unix!(elem(last, 0)) |> DateTime.to_iso8601()},
       version: to_string(Application.spec(:polianka, :vsn) || "")
     }}
  end
end
