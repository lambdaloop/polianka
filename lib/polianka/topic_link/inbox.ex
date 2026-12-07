defmodule Polianka.TopicLink.Inbox do
  @moduledoc """
  Lili's commands for a topic that lives on a topic node: durable, delivered in the order they were queued, once.

  It reuses `Polianka.EdgeLink.CmdLog`: the inbox of topic T is the hidden topic `_cmd:t:<T>` (CmdLog edge key
  `t:<T>`), with the same `command.created` / `command.result` events and fold, so nothing new is stored.

  **Deadlines and the migration window.** The inbox clock stops while the hub is frozen: `pause/2` records when,
  `resume/2` adds the length to a running total, and `clock/2 = wall - total - (time since a pause began)`. A
  record's `expires_at` is written in that clock, so every deadline is extended by exactly the window length when
  the hub unfreezes.

  **Pending commands of today's edge log** (`_cmd:<edge>`, the pending half of `Export.Commands.split/2`) enter
  through `import_pending/3` with their original ids, once: importing again adds nothing.
  """
  alias Polianka.EdgeLink.CmdLog
  alias Polianka.EventStore

  @pause_key "inbox_pause"

  @doc "The CmdLog edge key of the inbox of `topic`."
  def key(topic), do: "t:" <> topic

  @doc "The inbox clock in ms: wall time minus the time the hub spent frozen."
  @spec clock(term, integer) :: integer
  def clock(store, now \\ wall()) do
    %{"total_ms" => total, "since" => since} = pause_state(store)
    now - total - if(since, do: now - since, else: 0)
  end

  @doc "The wall-clock ms at which `expires_at` (inbox clock) falls, as seen at `now`: what a node compares with."
  @spec wall_ms(term, integer, integer) :: integer
  def wall_ms(store, expires_at, now \\ wall()) do
    %{"total_ms" => total, "since" => since} = pause_state(store)
    expires_at + total + if(since, do: now - since, else: 0)
  end

  @doc "Stop the inbox clock (the hub froze). A second call keeps the first start."
  @spec pause(term, integer) :: :ok
  def pause(store, now \\ wall()) do
    case pause_state(store) do
      %{"since" => nil} = s -> put_pause(store, %{s | "since" => now})
      _ -> :ok
    end
  end

  @doc "Start the inbox clock again: the frozen time is added to the total."
  @spec resume(term, integer) :: :ok
  def resume(store, now \\ wall()) do
    case pause_state(store) do
      %{"since" => since, "total_ms" => total} when is_integer(since) ->
        put_pause(store, %{"total_ms" => total + max(now - since, 0), "since" => nil})

      _ ->
        :ok
    end
  end

  @doc "Queue `cmd` for `topic` under `idem_key`. `{:ok, status}`: `\"pending\"` for a new one, the old status for a repeat."
  @spec enqueue(term, String.t(), String.t(), term, non_neg_integer, integer) :: {:ok, String.t()} | {:error, term}
  def enqueue(store, topic, idem_key, cmd, ttl_ms, now \\ wall()) do
    with {:ok, recs} <- CmdLog.load(store, key(topic)) do
      case recs do
        %{^idem_key => old} ->
          {:ok, old["status"]}

        _ ->
          rec = %{
            "edge" => key(topic),
            "id" => idem_key,
            "cmd" => cmd,
            "created_ms" => now,
            "expires_at" => clock(store, now) + ttl_ms,
            "status" => "pending"
          }

          with {:ok, _} <- CmdLog.create(store, rec), do: {:ok, "pending"}
      end
    end
  end

  @doc "The inbox record of `idem_key` (status `expired` when its deadline passed unanswered), or `nil`."
  @spec status(term, String.t(), String.t(), integer) :: map | nil
  def status(store, topic, idem_key, now \\ wall()) do
    case CmdLog.load(store, key(topic)) do
      {:ok, %{^idem_key => rec}} -> view(store, rec, now)
      _ -> nil
    end
  end

  @doc """
  Open commands in the order they were queued. Those whose deadline passed are answered `expired` first (a result
  event each) and left out.
  """
  @spec pending(term, String.t(), integer) :: [map]
  def pending(store, topic, now \\ wall()) do
    case CmdLog.load(store, key(topic)) do
      {:ok, recs} ->
        open =
          recs
          |> Map.values()
          |> Enum.filter(&(&1["status"] == "pending"))
          |> Enum.sort_by(&{&1["created_ms"], &1["id"]})

        {live, late} = Enum.split_with(open, &(&1["expires_at"] > clock(store, now)))
        Enum.each(late, &result(store, topic, &1["id"], "expired", nil))
        live

      _ ->
        []
    end
  end

  @doc "Record the node's answer to `cmd_id`. `:ok`, also for one already answered (the first answer stands)."
  @spec result(term, String.t(), String.t(), String.t(), term) :: :ok | {:error, term}
  def result(store, topic, cmd_id, status, result) do
    with {:ok, recs} <- CmdLog.load(store, key(topic)) do
      case recs do
        %{^cmd_id => %{"status" => "pending"}} ->
          ev = %{
            "id" => "cmdres-" <> key(topic) <> ":" <> cmd_id,
            "type" => "command.result",
            "node" => key(topic),
            "payload" => %{"cmd_id" => cmd_id, "status" => status, "result" => result}
          }

          with {:ok, _} <- EventStore.append(store, CmdLog.topic(key(topic)), [ev]), do: :ok

        _ ->
          :ok
      end
    end
  end

  @doc """
  Append the records `recs` (maps with an `"id"`, from `_cmd:<edge>`) as pending commands of `topic` with their
  original ids. Ids already in the inbox are skipped. `{:ok, added}`.
  """
  @spec import_pending(term, String.t(), [map]) :: {:ok, non_neg_integer} | {:error, term}
  def import_pending(store, topic, recs) do
    with {:ok, have} <- CmdLog.load(store, key(topic)) do
      new = Enum.reject(recs, &Map.has_key?(have, &1["id"]))

      Enum.reduce_while(new, {:ok, 0}, fn rec, {:ok, n} ->
        case EventStore.append(store, CmdLog.topic(key(topic)), [imported(topic, rec)]) do
          {:ok, _} -> {:cont, {:ok, n + 1}}
          e -> {:halt, {:error, e}}
        end
      end)
    end
  end

  @doc """
  Records migration (lane D1, rule 2): store every open inbox command of `topic` as a `message` request in `rstore`
  with its original id (= idem key), the old frame as data and its deadline in wall ms. Repeats add nothing.
  `{:ok, added}`.
  """
  @spec backfill(term, term, String.t(), String.t(), integer) :: {:ok, non_neg_integer} | {:error, term}
  def backfill(store, rstore, topic, writer \\ "hub", now \\ wall()) do
    alias Polianka.Records.{Message, Store}

    pending(store, topic, now)
    |> Enum.reduce_while({:ok, 0}, fn rec, {:ok, n} ->
      had = Store.get(rstore, Message.kind(), rec["id"], "request")
      data = Map.put(Message.data_of_command(rec["cmd"] || %{}), "at", rec["created_ms"])
      dl = wall_ms(store, rec["expires_at"], now)

      case had || Message.send(rstore, writer, topic, rec["id"], data, deadline_ms: dl) do
        %{} = _old -> {:cont, {:ok, n}}
        {:ok, _} -> {:cont, {:ok, n + 1}}
        {:error, :id_taken} -> {:cont, {:ok, n}}
        e -> {:halt, {:error, e}}
      end
    end)
  end

  @doc """
  Records rollback (lane D1, rule 4): rebuild the old queue of `topic` as the stored messages minus the delivered
  (and otherwise final) ones, with their original ids. Ids already in the inbox are skipped. `{:ok, added}`.
  """
  @spec rebuild_old(term, term, String.t(), non_neg_integer) :: {:ok, non_neg_integer} | {:error, term}
  def rebuild_old(store, rstore, topic, ttl_ms \\ 600_000) do
    alias Polianka.Records.{Message, Record, Store}

    open =
      Store.list(rstore, kinds: [Message.kind()], topic: topic, half: "request")
      |> Enum.reject(&Record.final?/1)
      |> Enum.sort_by(&{&1.data["at"] || 0, &1.id})
      |> Enum.map(fn r ->
        %{
          "id" => r.id,
          # with the record id as cmd id: the session's claim dedupes it against a hand by the records path
          "cmd" => Map.put(r.data["cmd"] || %{}, "cmd_id", r.id),
          "created_ms" => r.data["at"] || wall(),
          "expires_at" => clock(store) + ttl_ms
        }
      end)

    import_pending(store, topic, open)
  end

  # the event id carries the inbox key: the original `command.created` of the same command (in `_cmd:<edge>`) has
  # the id `cmd-<id>` already, and a store keeps one event per id
  defp imported(topic, rec) do
    rec = Map.merge(rec, %{"edge" => key(topic), "status" => "pending"})

    %{
      "id" => "cmd-" <> key(topic) <> ":" <> rec["id"],
      "type" => "command.created",
      "node" => key(topic),
      "payload" => rec
    }
  end

  defp view(store, %{"status" => "pending", "expires_at" => at} = rec, now),
    do: if(at <= clock(store, now), do: %{rec | "status" => "expired"}, else: rec)

  defp view(_store, rec, _now), do: rec

  defp pause_state(store) do
    with {:ok, text} when is_binary(text) <- EventStore.meta_get(store, @pause_key),
         {:ok, %{"total_ms" => t} = s} when is_integer(t) <- JSON.decode(text) do
      Map.put_new(s, "since", nil)
    else
      _ -> %{"total_ms" => 0, "since" => nil}
    end
  end

  defp put_pause(store, s), do: EventStore.meta_put(store, @pause_key, JSON.encode!(s))

  defp wall, do: System.os_time(:millisecond)
end
