defmodule PoliankaWeb.ExtHttp.Ops do
  @moduledoc """
  Topic archive / unarchive for the web actions: `topic.archived|unarchived` events appended to the
  topic and reduced by `Polianka.Projection`. Results are `{:ok, body} | {:error, http_status, body}`.

  On a machine serving the topic's pages (`PoliankaWeb.Read.Select.machine_topic/1`) this BEAM cannot write the
  topic (its node holds `topic.db`): archive and unarchive then run in the topic's node (`Polianka.Machine.Pages.Node`).
  """
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Topic
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.Select

  @t 5_000
  @live ~w(starting running working waiting_watch waiting_ask idle claimed errored)

  # ---------------------------------------------------------------- topics

  def archive_topic(tid, stop, actor, via) do
    case Select.machine_topic(tid) do
      nil -> archive_here(tid, stop, actor, via)
      t -> in_node(t, {:archive_topic, stop, actor, via})
    end
  end

  def unarchive_topic(tid, actor, via) do
    case Select.machine_topic(tid) do
      nil -> unarchive_here(tid, actor, via)
      t -> in_node(t, {:unarchive_topic, actor, via})
    end
  end

  @doc "Archive in this BEAM, which holds the topic (the hub, or the topic's node)."
  def archive_here(tid, stop, actor, via) do
    with {:ok, t} <- topic(tid),
         {:ok, live} <- live_sessions(tid) do
      if stop == nil and live != [] do
        {:error, 409,
         %{
           "error" => "live_sessions",
           "detail" => "#{length(live)} session(s) still running",
           "live" => Enum.map(live, & &1["name"])
         }}
      else
        cmds = if stop && live != [], do: close_topic(tid, actor, via), else: []

        with :ok <-
               if(t["archived"] in [1, true],
                 do: :ok,
                 else:
                   append(
                     tid,
                     nil,
                     "topic.archived",
                     %{"topic" => tid, "stop_sessions" => stop == true, "actor" => actor, "via" => via},
                     "topic #{t["name"]} archived"
                   )
               ) do
          # always sent: re-archiving an archived topic retries a pause the edge missed while offline
          paused = watch_pause(tid, true, actor, via)
          {:ok, %{"topic" => tid, "archived" => true, "stopped" => cmds, "watches_paused" => paused}}
        end
      end
    end
  end

  @doc "Unarchive in this BEAM, which holds the topic (the hub, or the topic's node)."
  def unarchive_here(tid, actor, via) do
    with {:ok, t} <- topic(tid),
         :ok <-
           if(t["archived"] in [1, true],
             do:
               append(
                 tid,
                 nil,
                 "topic.unarchived",
                 %{"topic" => tid, "actor" => actor, "via" => via},
                 "topic #{t["name"]} unarchived"
               ),
             else: :ok
           ) do
      {:ok, %{"topic" => tid, "archived" => false, "watches_resumed" => watch_pause(tid, false, actor, via)}}
    end
  end

  # ---------------------------------------------------------------- plumbing

  defp in_node(tid, op) do
    case MachinePages.call(tid, op) do
      {:ok, {:ok, _} = ok} -> ok
      {:ok, {:error, code, %{} = body}} -> {:error, code, body}
      {:ok, other} -> {:error, 502, %{"error" => "bad_reply", "detail" => inspect(other)}}
      {:error, r} -> {:error, 503, %{"error" => "node_unavailable", "detail" => node_down(r)}}
    end
  end

  defp node_down(r), do: "the topic's node did not answer (#{inspect(r)}); open the topic to start it, then try again"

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

  defp live_sessions(tid), do: live_from(Read.table(tid, "sessions", timeout: @t))

  @doc false
  def live_from(res) do
    case res do
      {:ok, rows} ->
        {:ok,
         rows
         |> Enum.filter(&(&1["is_root"] not in [1, true] and &1["status"] in @live))
         |> Enum.sort_by(&(&1["created_at"] || ""))}

      # an unreadable session table must not look like "nothing is running"
      _ ->
        {:error, 503, %{"error" => "sessions_unreadable", "detail" => "could not read the topic's sessions, try again"}}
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

  # the edge pauses (on? true) or resumes (false) the topic's armed watches and their held wakes; false when the edge
  # is offline, and the pause is then retried by archiving the topic again
  defp watch_pause(tid, on?, actor, via) do
    c = %{
      "op" => "topic_watches",
      "args" => %{"topic" => tid, "paused" => on?, "why" => "topic_archived"},
      "node" => nil,
      "actor" => actor,
      "via" => via
    }

    match?({:ok, _}, safe(fn -> Topic.command(tid, c, @t) end))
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
