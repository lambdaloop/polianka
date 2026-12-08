defmodule Polianka.TopicNode.OpenApi do
  @moduledoc """
  The backend `Polianka.CLI.Open` runs against inside a topic node (the cli.sock `open` verb): the node's own runtime,
  which holds only this topic's sessions. A node never asks the hub who owns a topic. It creates exactly one topic:
  its own, named by the id the launcher gave it (`bin/polianka-node create`), when no session of it exists yet.
  """
  alias Polianka.TopicNode.Boot

  defdelegate sessions(), to: Polianka.CLI.Open
  defdelegate handle(cmd), to: Polianka.CLI.Open
  defdelegate info(sid), to: Polianka.CLI.Open

  @doc """
  The topic this node holds (`Boot.config()[:id]`): an open on a node resolves it by this id, never by a name lookup
  that races the tables' restore at boot (dev/sessions/records-build/quint/topic_open.qnt, OWN_TOPIC).
  """
  def own_topic, do: Boot.config()[:id]

  @doc """
  `kw` is `CLI.Open.create/2`'s (host, cwd, slug, explicit), plus `:sessions_fun` and `:command` for tests.

  The check and the creation run under one lock per topic id (topic_open.qnt CREATE_SERIAL): of two racing opens one
  creates and the other finds that manager and attaches to it (`existing: true`); a topic whose manager has ended is
  never created again.
  """
  def create(name, kw) do
    cfg = Boot.config()
    id = cfg[:id]
    {sessions_fun, kw} = Keyword.pop(kw, :sessions_fun, &sessions/0)

    if is_binary(id),
      do: :global.trans({{__MODULE__, :create}, id}, fn -> create_once(name, id, cfg, kw, sessions_fun) end, [node()]),
      else: {:error, "this topic node has no topic id"}
  end

  defp create_once(name, id, cfg, kw, sessions_fun) do
    rows = for s <- sessions_fun.(), s["topic"] == id, do: s
    mgrs = Enum.filter(rows, &(&1["role"] in ["manager", "root"]))

    case Enum.split_with(mgrs, &(&1["status"] not in ~w(complete killed dead released))) do
      {[m | _], _} ->
        {:ok, %{topic: id, manager: m["id"], existing: true}}

      {[], [m | _]} ->
        {:error, "topic #{id} has ended (its manager #{m["id"]} is #{m["status"]}): open another topic under a new name"}

      {[], []} when rows != [] ->
        {:error, "this topic node already holds topic #{id} without a manager: open it with its own folder and name"}

      {[], []} ->
        host = cfg[:edge] || :inet.gethostname() |> elem(1) |> to_string()
        opts = kw |> Keyword.put(:id, id) |> Keyword.put(:host, host) |> Keyword.put_new(:command, &spawn_manager/3)
        Polianka.Topic.create(name, opts)
    end
  end

  # the manager's `spawn` goes to this node's own runtime, the way the hub's edge queue would hand it over
  defp spawn_manager(_edge, _idem_key, cmd) do
    case handle(cmd) do
      %{"accepted" => true} = r -> {:ok, r}
      %{"error" => e} -> {:error, e}
      other -> {:error, "spawn refused: #{inspect(other)}"}
    end
  end

  # the topic's own name (a rename changes it, not the manager row's slug), so `open <new name>` finds it
  # while the tables still restore at boot, the node's own topic falls back to its registry slug (index.json)
  def topic_name(tid) do
    case Polianka.CLI.Open.name_state(tid, 2_000) do
      {:ok, n} -> n
      _ -> if tid == own_topic(), do: registry_slug(tid)
    end
  end

  defdelegate name_state(tid), to: Polianka.CLI.Open

  defp registry_slug(tid) do
    case Polianka.TopicNode.Registry.read(Boot.config()[:topics_dir]) do
      %{^tid => %{"slug" => s}} when is_binary(s) -> s
      _ -> nil
    end
  end
  def moved(_slug, _cwd), do: :none
end
