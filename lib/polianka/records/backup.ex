defmodule Polianka.Records.Backup do
  @moduledoc """
  A verified copy of one topic's store, taken before risky operations (`scripts/topic-backup.sh TOPIC`).
  """

  alias Polianka.Topic.Store, as: TopicStore
  alias Polianka.TopicLink.Hub
  alias Polianka.TopicNode.Paths

  @doc """
  A fresh verified copy of `topic`'s store (`Polianka.EventStore.snapshot/3`). A topic homed on this machine (its
  `cli.sock` under the topics dir) is copied by its node, which holds the file's lock (the `backup` verb of
  `Polianka.TopicNode.CliSocket`, into `<topic dir>/backups/`). A topic no node homes here and the hub does not
  link (hub-hosted) is copied from the hub-held store (`Polianka.Topic.Store.name/1`) into
  `<backup_dir>/records/<topic>/`. Returns `{:ok, path}`, `{:error, :node_down}` (the node does not answer),
  `{:error, :node_not_local}` (linked from another machine, or homed on a node the catalog names and no link is up:
  run it there), `{:error, {:unknown_topic, topic}}` (no node homes it and the hub holds no event of it), or an error
  labelled by its source: `{:catalog, _}` (the owner catalog, read without writing), `{:store, _}` (the hub-held
  store), `{:snapshot, _}` (the copy itself), `{:node, _}` (the node's reply).

  Options: `topics_dir` (`Polianka.Machine.Pages.topics_dir/0`), `backup_dir` (`config :backup_dir`),
  `topic_store`, `catalog_store` (`Polianka.EventStore`), `hub`, `backup_ms` (10 min).
  """
  def backup_topic(topic, opts \\ []) when is_binary(topic) do
    timeout = opts[:backup_ms] || 600_000
    dir = Paths.valid_id?(topic) && topic_dir(topic, opts)

    cond do
      not Paths.valid_id?(topic) ->
        {:error, {:bad_topic, topic}}

      dir && File.exists?(Path.join(dir, "cli.sock")) ->
        ask_backup(Path.join(dir, "cli.sock"), timeout)

      dir && File.exists?(Path.join(dir, "topic.db")) ->
        {:error, :node_down}

      topic in live_topics(opts) ->
        {:error, :node_not_local}

      true ->
        hub_hosted_backup(topic, opts, timeout)
    end
  end

  # Only a topic the hub really hosts is copied from the hub-held store: a topic homed on a node of another machine
  # (catalog owner `topic_node`) whose link is down, or a topic with no events at all, would otherwise "back up"
  # a store that holds no real copy of it.
  defp hub_hosted_backup(topic, opts, timeout) do
    store = opts[:topic_store] || TopicStore.name(topic)
    catalog = opts[:catalog_store] || Polianka.EventStore

    case catalog_row(catalog, topic) do
      {:ok, %{"owner" => "topic_node"}} ->
        {:error, :node_not_local}

      {:ok, _} ->
        case Polianka.EventStore.Reader.last_seq(store, topic) do
          n when is_integer(n) and n > 0 -> hub_backup(topic, opts, timeout)
          n when is_integer(n) -> {:error, {:unknown_topic, topic}}
          e -> {:error, {:store, e}}
        end

      e ->
        e
    end
  end

  # read only: a backup must not hand a record back to the entity row (`Catalog.get!/2` would)
  defp catalog_row(catalog, topic) do
    {:ok, Polianka.TopicLink.Catalog.peek!(catalog, topic)}
  rescue
    e -> {:error, {:catalog, Exception.message(e)}}
  catch
    :exit, why -> {:error, {:catalog, why}}
  end

  defp topic_dir(topic, opts) do
    case opts[:topics_dir] || Polianka.Machine.Pages.topics_dir() do
      d when is_binary(d) -> Path.join(d, topic)
      _ -> nil
    end
  end

  defp hub_backup(topic, opts, timeout) do
    store = opts[:topic_store] || TopicStore.name(topic)

    case opts[:backup_dir] || Polianka.Config.get(:backup_dir) do
      root when is_binary(root) ->
        dest = Path.join([root, "records", topic, "records-#{stamp()}.db"])

        case Polianka.EventStore.snapshot(store, dest, timeout) do
          {:ok, info} -> {:ok, info.path}
          {:error, why} -> {:error, {:snapshot, why}}
        end

      _ ->
        {:error, :no_backup_dir}
    end
  catch
    :exit, why -> {:error, {:store, why}}
  end

  defp stamp, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> Calendar.strftime("%Y%m%dT%H%M%S.%fZ")

  # one request line to the node's cli.sock; it closes the connection after its one reply line
  defp ask_backup(sock, timeout) do
    until = System.monotonic_time(:millisecond) + timeout

    case :gen_tcp.connect({:local, sock}, 0, [:binary, active: false, packet: :raw], 1_000) do
      {:ok, s} ->
        try do
          with :ok <- :gen_tcp.send(s, JSON.encode!(%{"verb" => "backup"}) <> "\n"),
               {:ok, bin} <- recv(s, [], until),
               do: decode_backup(bin)
        after
          :gen_tcp.close(s)
        end

      {:error, _} ->
        {:error, :node_down}
    end
  end

  defp recv(s, acc, until) do
    case :gen_tcp.recv(s, 0, max(until - System.monotonic_time(:millisecond), 0)) do
      {:ok, b} -> recv(s, [acc | b], until)
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, :timeout} -> {:error, :node_down}
      {:error, why} -> {:error, why}
    end
  end

  defp decode_backup(""), do: {:error, :node_down}

  defp decode_backup(bin) do
    case JSON.decode(bin) do
      {:ok, %{"ok" => true, "path" => p}} -> {:ok, p}
      {:ok, %{"error" => e}} -> {:error, {:node, e}}
      _ -> {:error, {:node, :bad_reply}}
    end
  end

  @doc "`backup_topic/2` for `scripts/topic-backup.sh`: prints the path or a `topic-backup: no backup:` line."
  def cli_backup(topic, opts \\ []) do
    case backup_topic(topic, opts) do
      {:ok, path} -> IO.puts("topic-backup: #{path}")
      {:error, why} -> IO.puts("topic-backup: no backup: #{inspect(why)}")
    end
  end

  defp live_topics(opts) do
    hub = opts[:hub] || Polianka.TopicLink.Hub

    if is_atom(hub) and Process.whereis(hub) == nil,
      do: [],
      else: hub |> Hub.links() |> Map.keys()
  catch
    :exit, _ -> []
  end
end
