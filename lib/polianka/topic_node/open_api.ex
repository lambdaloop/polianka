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

  @doc "`kw` is `CLI.Open.create/2`'s (host, cwd, slug, explicit), plus `:sessions_fun` and `:command` for tests."
  def create(name, kw) do
    cfg = Boot.config()
    id = cfg[:id]
    {sessions_fun, kw} = Keyword.pop(kw, :sessions_fun, &sessions/0)

    cond do
      not is_binary(id) ->
        {:error, "this topic node has no topic id"}

      Enum.any?(sessions_fun.(), &(&1["topic"] == id)) ->
        {:error, "this topic node already holds topic #{id}: open it with its own folder and name"}

      true ->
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
  defdelegate topic_name(tid), to: Polianka.CLI.Open
  def moved(_slug, _cwd), do: :none
end
