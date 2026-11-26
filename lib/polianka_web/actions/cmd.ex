defmodule PoliankaWeb.Actions.Cmd do
  @moduledoc """
  Command plumbing shared by the action modules: build and send a topic command.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Read

  # -------- helpers for the ops above

  def topic_cmd(tid, op, args, opts) when is_binary(tid), do: cmd(tid, nil, op, args, opts)
  def topic_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic: required"}}

  def ledger_cmd(tid, op, entry, opts) when is_binary(tid),
    do: root_cmd(tid, "ledger", %{"op" => op, "entry" => entry}, opts)

  def ledger_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic required"}}

  def ledger_target(eid, opts) do
    with {:ok, tid} <- need_topic(opts),
         {:ok, r} <- find_row(tid, "ledger_entries", eid, opts),
         do: {:ok, Map.update(r, "topic", tid, &(&1 || tid))}
  end

  def need_topic(opts),
    do: if(is_binary(opts[:topic]), do: {:ok, opts[:topic]}, else: {:error, {:bad_arg, "topic: required"}})

  def find_row(tid, table, id, opts) do
    with {:ok, rows} <- Read.table(tid, table, opts),
         do:
           (case Enum.find(rows, &(&1["id"] == id)) do
              nil -> {:error, :not_found}
              r -> {:ok, r}
            end)
  end

  def owner_or_root(tid, owner, opts) do
    case is_binary(owner) && find_row(tid, "sessions", owner, opts) do
      {:ok, _} -> {:ok, owner}
      _ -> root_of(tid, opts)
    end
  end

  def fields(t), do: dec(t["fields"]) || %{}

  def dec(v) when is_binary(v),
    do:
      (case JSON.decode(v) do
         {:ok, x} -> x
         _ -> nil
       end)

  def dec(v), do: v

  def by_human, do: %{"by" => %{"kind" => "human", "node" => nil, "via" => "web"}, "source" => %{"by" => "human"}}

  def blank(v) when v in [nil, ""], do: nil

  def blank(v) when is_binary(v),
    do:
      (case String.trim(v) do
         "" -> nil
         s -> s
       end)

  def blank(v), do: v

  def drop_nil(m), do: Map.reject(m, fn {_, v} -> v == nil end)

  def to_int(v) when is_integer(v), do: v
  # malformed numbers are a bad argument (400), never a crash (H42)
  def to_int(v),
    do:
      (case Integer.parse(String.trim(to_string(v))) do
         {n, ""} -> n
         _ -> nil
       end)

  # ------------------------------------------------------------------ plumbing

  def node_cmd(nid, op, args, opts) do
    with {:ok, tid} <- Read.topic_of(nid, Read.timeout(opts)), do: cmd(tid, nid, op, args, opts)
  end

  def root_cmd(tid, op, args, opts) when is_binary(tid) do
    with {:ok, root} <- root_of(tid, opts), do: cmd(tid, root, op, args, opts)
  end

  def root_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic: required"}}

  def root_of(tid, opts) do
    with {:ok, ts} <- Read.table(tid, "topics", opts) do
      case Enum.find(ts, &(&1["id"] == tid)) do
        %{"root_session" => r} when is_binary(r) -> {:ok, r}
        _ -> {:error, :not_found}
      end
    end
  end

  def cmd(tid, node, op, args, opts) do
    t = Read.timeout(opts)

    with {:ok, _} <- Read.ensure_topic(tid, t) do
      c = %{
        "op" => op,
        "args" => args,
        "node" => node,
        "actor" => opts[:actor] || "human",
        "via" => "web",
        "idem_key" => opts[:idem_key]
      }

      case safe(fn -> Topic.command(tid, c, t) end) do
        {:ok, %{"id" => id}} -> {:ok, id}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  def safe(f) do
    f.()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, r}}
  end
end
