defmodule Polianka.Locality do
  @moduledoc """
  The one place that decides whether a same-node or same-machine shortcut applies.

  Core (hub) and edge (host) often run in one BEAM node, but they may also run on different
  machines joined only by the edge link. Code that wants to call the other role directly asks
  here first; when the answer is no it takes the link path, which works everywhere.

  In the default `:auto` mode every predicate answers what the process table says (the same
  checks the call sites made before). `config :polianka, :locality, :remote` makes the node
  behave as if the other role were on another machine: the cross-role shortcuts report "not
  here" (topic rows go over the link, the core's blob fetch uses the `blob_get` frame, the core
  does not wake a root server directly). Tests use it to exercise the remote paths in one node.
  Same-role checks (this edge's own link client, the session registry) are not affected.
  """

  @doc "`:auto` (default) or `:remote` (cross-role shortcuts off)."
  def mode, do: Polianka.Config.get(:locality)

  @doc "True when the cross-role shortcuts are forced off."
  def remote?, do: mode() == :remote

  @doc """
  Whether `server` (a registered name or a pid) runs in this node. `cross: true` marks a server
  of the other role (core asking about an edge server or the reverse): forced remote mode hides it.
  """
  def local?(server, opts \\ []) do
    if opts[:cross] && remote?(), do: false, else: alive?(server)
  end

  defp alive?(name) when is_atom(name) and name not in [nil, true, false], do: Process.whereis(name) != nil
  defp alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp alive?(_), do: false

  @doc "The core role (topics) runs in this node."
  def core_local?, do: local?(Polianka.Topics, cross: true)

  @doc "The edge role (host runtime) runs in this node."
  def edge_local?, do: local?(Polianka.Edge.Runtime, cross: true)

  @doc "Core's PubSub is reachable here (page streams, store event follow)."
  def core_pubsub?, do: local?(Polianka.PubSub, cross: true)

  @doc "This node's PubSub is up (same-role broadcast)."
  def pubsub?, do: local?(Polianka.PubSub)

  @doc """
  The topic's root server pid when it runs in this node, else nil. `cross: true` when the caller is
  core (the root server lives with the edge that hosts the topic's manager).
  """
  def root_server(topic, opts \\ []) do
    if opts[:cross] && remote?(), do: nil, else: Polianka.Root.Server.whereis(topic)
  end

  @doc """
  A topic's projected rows for `table`: `{:ok, rows}` (maps only) or `{:error, reason}`.
  Read from the topic directly when core runs here, else over the edge link (a non-durable
  `_topic_rows` request answered by core). Options: `client` (link client), `timeout` (ms).
  """
  def topic_rows(topic, table, opts \\ []) do
    cond do
      remote?() ->
        link_rows(topic, table, opts)

      Process.whereis(Polianka.Topics) ->
        local_rows(topic, table)

      true ->
        # auto mode without core here: the direct read as before, the link when that fails
        with {:error, _} = e <- local_rows(topic, table) do
          if alive?(opts[:client] || Polianka.EdgeLink.Client), do: link_rows(topic, table, opts), else: e
        end
    end
  end

  defp local_rows(topic, table) do
    case Polianka.Topic.rows(topic, table) do
      {:ok, rows} when is_list(rows) -> {:ok, Enum.filter(rows, &is_map/1)}
      rows when is_list(rows) -> {:ok, Enum.filter(rows, &is_map/1)}
      e -> {:error, e}
    end
  catch
    k, e -> {:error, {k, e}}
  end

  defp link_rows(topic, table, opts) do
    client = opts[:client] || Polianka.EdgeLink.Client

    try do
      link_rows(topic, table, opts, client)
    catch
      k, e -> {:error, {k, e}}
    end
  end

  defp link_rows(topic, table, opts, client) do
    if alive?(client) do
      f = %{
        "t" => "tool_req",
        "req_id" => "rows-" <> Polianka.EdgeLink.Ulid.generate(),
        "tool" => "_topic_rows",
        "topic" => topic,
        "args" => %{"table" => table}
      }

      case Polianka.EdgeLink.Client.tool_req(client, f, opts[:timeout] || 10_000) do
        {:ok, %{"ok" => true, "details" => %{"rows" => rows}}} when is_list(rows) -> {:ok, Enum.filter(rows, &is_map/1)}
        {:ok, %{} = res} -> {:error, {:core, res["text"]}}
        e -> e
      end
    else
      {:error, :no_link}
    end
  end

  @doc "Core's answer to a `_topic_rows` request (`Polianka.EdgeLink.Core.tool_req/4`): a ToolResFrame."
  def rows_res(%{"req_id" => id} = f) do
    topic = f["topic"]
    table = get_in(f, ["args", "table"])

    r =
      if is_binary(topic) and is_binary(table) do
        case local_rows(topic, table) do
          {:ok, rows} -> {:ok, %{"text" => "#{length(rows)} rows", "details" => %{"rows" => rows}}}
          {:error, e} -> {:error, "rows unavailable: #{inspect(e, limit: 5)}"}
        end
      else
        {:error, "_topic_rows needs topic and args.table"}
      end

    Polianka.Tools.to_res_frame(id, r)
  catch
    k, e -> Polianka.Tools.to_res_frame(id, {:error, "rows unavailable: #{inspect({k, e}, limit: 5)}"})
  end

  @doc """
  This machine's id: `/etc/machine-id` (also `/var/lib/dbus/machine-id`), else the host name.
  Two processes with the same id see the same local file system.
  """
  def host_id do
    case Polianka.Config.get(:host_id) || :persistent_term.get({__MODULE__, :host_id}, nil) do
      nil ->
        id = read_host_id()
        :persistent_term.put({__MODULE__, :host_id}, id)
        id

      id ->
        id
    end
  end

  defp read_host_id do
    Enum.find_value(["/etc/machine-id", "/var/lib/dbus/machine-id"], fn p ->
      case File.read(p) do
        {:ok, s} -> if (s = String.trim(s)) != "", do: "machine:" <> s
        _ -> nil
      end
    end) || "host:" <> (:inet.gethostname() |> elem(1) |> to_string())
  end

  @doc """
  The edge's blob dir when core may read the edge's blob files itself: the edge said (hello) it
  runs on this machine (`host_id`) and gave an absolute `blob_dir`. nil means use `blob_get`.
  The caller still falls back to `blob_get` when a file is missing or its hash does not match.
  """
  def blob_dir(info) do
    with false <- remote?(),
         %{"host_id" => h, "blob_dir" => d} when is_binary(h) and is_binary(d) <- info,
         true <- h == host_id(),
         :absolute <- Path.type(d) do
      d
    else
      _ -> nil
    end
  end
end
