defmodule PoliankaWeb.ExtHttp.Ops do
  @moduledoc """
  Hub-side archive / unarchive / rename for the `/ext/*` routes (TS hub archive.py, rename.py).
  State is event-sourced like the TS hub: hub-origin `topic.archived|unarchived`, `topic.renamed`,
  `session.archived|unarchived` events appended to the topic, reduced by `Polianka.Projection`.
  Results are `{:ok, body} | {:error, http_status, body}` with the TS JSON shapes.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Read

  @t 5_000
  @live ~w(working waiting_watch waiting_ask idle claimed errored)
  @archivable ~w(complete stopped)
  @name_max 40

  # ---------------------------------------------------------------- topic list (pair.py _topic_list)

  def topic_list do
    case Read.topics(timeout: @t) do
      {:ok, list} ->
        list
        |> Enum.flat_map(fn s ->
          case topic_row(s.id) do
            {:ok, r} ->
              [%{"id" => s.id, "name" => r["name"], "title" => r["title"], "host" => r["host"], "folder" => r["folder"],
                 "root_session" => r["root_session"], "online" => s.online, "archived" => r["archived"] in [1, true],
                 "updated_at" => r["updated_at"] || s.updated_at}]

            _ ->
              []
          end
        end)
        |> Enum.sort_by(&(&1["updated_at"] || ""), :desc)

      _ ->
        []
    end
  end

  # ---------------------------------------------------------------- topics

  def archive_topic(tid, stop, actor, via) do
    with {:ok, t} <- topic(tid) do
      live = live_sessions(tid)

      if stop == nil and live != [] do
        {:error, 409, %{"error" => "live_sessions", "detail" => "#{length(live)} session(s) still running", "live" => Enum.map(live, & &1["name"])}}
      else
        cmds = if stop && live != [], do: close_topic(tid, actor, via), else: []

        with :ok <- if(t["archived"] in [1, true], do: :ok,
                       else: append(tid, nil, "topic.archived", %{"topic" => tid, "stop_sessions" => stop == true, "actor" => actor, "via" => via},
                         "topic #{t["name"]} archived")) do
          {:ok, %{"topic" => tid, "archived" => true, "stopped" => cmds}}
        end
      end
    end
  end

  def unarchive_topic(tid, actor, via) do
    with {:ok, t} <- topic(tid),
         :ok <- if(t["archived"] in [1, true],
                  do: append(tid, nil, "topic.unarchived", %{"topic" => tid, "actor" => actor, "via" => via}, "topic #{t["name"]} unarchived"),
                  else: :ok) do
      {:ok, %{"topic" => tid, "archived" => false}}
    end
  end

  def rename_topic(tid, new_name, actor, via) do
    with {:ok, t} <- topic(tid) do
      raw = String.trim(new_name || "")
      name = slugify(raw)
      old = t["name"]
      old_title = t["title"] || ""

      cond do
        name == "" ->
          {:error, 400, %{"error" => "empty_name", "detail" => "the name needs at least one letter or digit"}}

        name == old ->
          {:ok, %{"topic" => tid, "name" => old, "title" => old_title, "from" => old, "unchanged" => true}}

        taken = name_taken(name, tid) ->
          {:error, 409, %{"error" => "name_taken", "detail" => "#{name} is already a topic", "topic" => taken}}

        true ->
          title = if old_title == "" or old_title == old, do: name, else: old_title

          p = %{"topic" => tid, "from" => old, "to" => name, "title_from" => old_title, "title_to" => title, "actor" => actor, "via" => via}

          with :ok <- append(tid, t["root_session"], "topic.renamed", p, "renamed from #{old} to #{name}") do
            {:ok, %{"topic" => tid, "name" => name, "title" => title, "from" => old, "slug_changed" => raw != name}}
          end
      end
    end
  end

  @doc "Same rule as ext/src/config.ts slugify."
  def slugify(s) do
    (s || "")
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9-]+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
    |> String.slice(0, @name_max)
  end

  defp name_taken(name, tid), do: Enum.find_value(topic_list(), &(&1["name"] == name and &1["id"] != tid and &1["id"]))

  # ---------------------------------------------------------------- sessions (D53)

  def archive_session(sid, actor, via) do
    with {:ok, s} <- session(sid) do
      cond do
        s["is_root"] in [1, true] ->
          {:error, 409, %{"error" => "manager_cannot_archive", "detail" => "the topic's manager is archived with its topic"}}

        s["status"] not in @archivable ->
          {:error, 409, %{"error" => "live_session", "detail" => "complete or stop it first", "session_status" => s["status"]}}

        true ->
          with :ok <- if(archived?(s), do: :ok,
                         else: append(s["topic"], sid, "session.archived", %{"node" => sid, "topic" => s["topic"], "actor" => actor, "via" => via},
                           "session #{s["name"]} archived")) do
            {:ok, %{"node" => sid, "archived" => true}}
          end
      end
    end
  end

  def unarchive_session(sid, actor, via) do
    with {:ok, s} <- session(sid),
         :ok <- if(archived?(s),
                  do: append(s["topic"], sid, "session.unarchived", %{"node" => sid, "topic" => s["topic"], "actor" => actor, "via" => via},
                    "session #{s["name"]} unarchived"),
                  else: :ok) do
      {:ok, %{"node" => sid, "archived" => false}}
    end
  end

  defp archived?(s), do: s["archived_at"] not in [nil, ""]

  # ---------------------------------------------------------------- host revoke: close its /ws/ext links with 4002

  def close_host(alias) do
    for tid <- topic_ids(), pid = Topic.whereis(tid), is_pid(pid) do
      try do
        case :sys.get_state(pid, 1_000) do
          %{host: ^alias, conn: {cpid, _}} when is_pid(cpid) -> send(cpid, {:ext_close, 4002, "auth"})
          _ -> :ok
        end
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  defp topic_ids do
    case Read.topics(timeout: @t) do
      {:ok, l} -> Enum.map(l, & &1.id)
      _ -> []
    end
  end

  # ---------------------------------------------------------------- plumbing

  defp topic_row(tid) do
    with {:ok, rows} <- Read.table(tid, "topics", timeout: @t) do
      case Enum.find(rows, &(&1["id"] == tid)) do
        nil -> {:error, :not_found}
        r -> {:ok, r}
      end
    end
  end

  defp topic(tid) do
    case is_binary(tid) and String.starts_with?(tid, "t_") and topic_row(tid) do
      {:ok, r} -> {:ok, r}
      _ -> {:error, 404, %{"error" => "no_such_topic", "detail" => tid}}
    end
  end

  defp session(sid) do
    with {:ok, tid} <- Read.topic_of(sid, @t),
         {:ok, rows} <- Read.table(tid, "sessions", timeout: @t),
         %{} = s <- Enum.find(rows, &(&1["id"] == sid)) do
      {:ok, Map.put_new(s, "topic", tid) |> Map.update!("topic", &(&1 || tid))}
    else
      _ -> {:error, 404, %{"error" => "no_such_session", "detail" => sid}}
    end
  end

  defp live_sessions(tid) do
    if online?(tid) do
      case Read.table(tid, "sessions", timeout: @t) do
        {:ok, rows} -> rows |> Enum.filter(&(&1["is_root"] not in [1, true] and &1["status"] in @live)) |> Enum.sort_by(&(&1["created_at"] || ""))
        _ -> []
      end
    else
      []
    end
  end

  defp online?(tid) do
    case Topic.whereis(tid) do
      pid when is_pid(pid) -> match?({:ok, %{connected: true}}, safe(fn -> GenServer.call(pid, :info, 1_000) end))
      _ -> false
    end
  end

  # archive with stop: the sessions stop when their turns end (never cut), see Edge.Runtime close_topic
  defp close_topic(tid, actor, via) do
    c = %{"op" => "close_topic", "args" => %{"topic" => tid}, "node" => nil, "actor" => actor, "via" => via}

    case safe(fn -> Topic.command(tid, c, @t) end) do
      {:ok, %{"id" => id}} -> [id]
      _ -> []
    end
  end

  defp append(tid, node, type, payload, takeaway) do
    ev = %{"type" => type, "node" => node, "takeaway" => takeaway, "payload" => payload}

    case safe(fn -> Read.ensure_topic(tid, @t) && Topic.append(tid, [ev], @t) end) do
      {:ok, _} -> :ok
      other -> {:error, 503, %{"error" => "unavailable", "detail" => inspect(other)}}
    end
  end

  defp safe(f) do
    f.()
  catch
    :exit, r -> {:error, {:exit, r}}
  end
end
