defmodule Polianka.Topic.Create do
  @moduledoc """
  Native topic creation (spec §7): a topic whose sessions run on an Elixir edge.

  Appends `topic.hello` (host = edge, `"native" => true`, root_session = manager) and the
  manager's `session.spawned`, then routes a durable `spawn` (role manager) to the edge via
  `Polianka.Commands.Edge.enqueue/5`. Topic.Server marks the topic native from that hello and
  sends UI commands over EdgeLink instead of /ws/ext.
  """

  alias Polianka.Topic

  @spec create(String.t(), keyword) :: {:ok, %{topic: String.t(), manager: String.t()}} | {:error, term}
  def create(name, opts) when is_binary(name) do
    edge = Keyword.fetch!(opts, :host)
    id = opts[:id] || slug(name) <> "-" <> rand(3)
    sid = opts[:manager] || "s_" <> rand(8)
    title = opts[:title] || name
    task = opts[:task] || default_task(title)
    command = opts[:command] || (&default_command/3)

    hello = %{
      "type" => "topic.hello",
      "node" => sid,
      "payload" => %{
        "host" => edge,
        "edge" => edge,
        "native" => true,
        "root_mode" => "native",
        "capabilities" => Polianka.Edge.Runtime.capabilities(),
        "topic" => %{"id" => id, "name" => name, "title" => title, "root_session" => sid}
      }
    }

    spawned = spawned(sid)

    cmd = spawn_cmd(opts, id, sid, task)

    with {:ok, _} <- Topic.ensure_started(id),
         {:ok, _} <- Topic.append(id, [hello, spawned]),
         {:ok, _} <- command.(edge, "spawn:" <> sid, cmd) do
      {:ok, %{topic: id, manager: sid}}
    else
      {:error, _} = e -> e
      other -> {:error, other}
    end
  end

  defp spawn_cmd(opts, id, sid, task) do
    cmd = %{
      "op" => "spawn",
      "session" => sid,
      "topic" => id,
      "role" => "manager",
      "name" => "manager",
      "model" => opts[:model],
      "spawn" => %{"task" => task, "context" => opts[:context]}
    }

    # a folder topic (`polianka topic open <slug>`): the manager works in the folder, found by cwd + slug
    cmd = cmd |> put_opt("cwd", opts[:cwd]) |> put_opt("slug", opts[:slug])

    # an explicit create (`polianka topic open`, Lili's terminal) attaches the topic's lease before its manager starts
    if opts[:explicit] == true, do: Map.put(cmd, "explicit", true), else: cmd
  end

  defp spawned(sid) do
    session = %{"id" => sid, "name" => "manager", "parent" => nil, "depth" => 0, "kind" => "jcode"}
    session = Map.merge(session, %{"status" => "starting", "role" => "manager"})
    %{"type" => "session.spawned", "node" => sid, "payload" => %{"session" => session}}
  end

  defp default_task(title) do
    "You manage the topic \"#{title}\". Wait for Lili's instructions; use hub_note to report and hub_spawn for workers."
  end

  defp default_command(e, idem_key, cmd) do
    Polianka.Commands.Edge.enqueue(e, idem_key, cmd, 60_000)
  end

  defp put_opt(m, _k, nil), do: m
  defp put_opt(m, k, v), do: Map.put(m, k, v)

  defp slug(name) do
    s = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.trim("-") |> String.slice(0, 40)
    if s == "", do: "topic", else: s
  end

  defp rand(n), do: Base.encode16(:crypto.strong_rand_bytes(n), case: :lower)
end
