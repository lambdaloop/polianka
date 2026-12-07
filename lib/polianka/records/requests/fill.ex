defmodule Polianka.Records.Requests.Fill do
  @moduledoc """
  Migration of the edge command log (`Polianka.EdgeLink.CmdLog`, topic `"_cmd:<edge>"`) to request records
  (spec c13).

    * `fill/4` turns every open command (a `command.created` with no `command.result`) into an `adhoc` request
      with the same id, owned by `machine:<edge>`. It runs inside the owner (the hub writes the log), is
      idempotent (same writer, same id, same row) and can be rerun from the start of the log at any time.
    * `old_queue/3` is the rollback: the old pending map rebuilt as stored minus delivered (a command whose
      record is final carries its result, exactly as a `command.result` event would have).
    * `result/5` records an edge answer keyed by id: a repeated `command.result` is the same row (issue 3).
    * `shadow/3` runs the old fold and compares it with the records view (`Polianka.Records.Shadow`).

  The switch is `adhoc` on the topic `"_cmd:<edge>"`; nothing here acts while it is `"old"`. These records are
  edge commands, not hub actions: they carry `data["via"] = "cmd_log"`, their owner is the edge's machine, and
  their result comes from the edge (`result/5`). `Polianka.Records.Requests.Adhoc` never runs or cards them.
  """
  alias Polianka.EdgeLink.CmdLog
  alias Polianka.Records.{Record, Requests, Shadow, Switch}

  @kind "adhoc"
  @writer "hub"

  def kind, do: @kind
  def owner(edge), do: "machine:" <> edge
  def topic(edge), do: CmdLog.topic(edge)
  def mode(rstore, edge), do: Switch.mode(rstore, @kind, topic(edge))

  @doc "Open commands of the log of `edge`: `{:ok, [command]}` oldest first."
  def open_commands(cmd_store, edge) do
    with {:ok, map} <- CmdLog.load(cmd_store, edge) do
      {:ok,
       map
       |> Map.values()
       |> Enum.filter(&(&1["status"] == "pending"))
       |> Enum.sort_by(&{&1["created_ms"] || 0, &1["id"]})}
    end
  end

  @doc "Request fields for one command record."
  def fields(edge, %{"id" => _} = c) do
    [
      topic: topic(edge),
      owner: owner(edge),
      parent: false,
      deadline_ms: c["expires_at"],
      data: %{"cmd" => c["cmd"], "edge" => edge, "via" => "cmd_log", "created_ms" => c["created_ms"]}
    ]
  end

  @doc """
  Fill the records of `edge` from its log. Returns `{:ok, %{filled: [id], errors: [{id, why}]}}`. Ids already
  present (an earlier fill, or the new path) are left as they are.
  """
  def fill(cmd_store, rstore, edge, writer \\ @writer) do
    with {:ok, open} <- open_commands(cmd_store, edge) do
      {ok, bad} =
        Enum.reduce(open, {[], []}, fn c, {ok, bad} ->
          case Requests.submit(rstore, writer, @kind, c["id"], fields(edge, c)) do
            {:ok, _} -> {[c["id"] | ok], bad}
            {:error, why} -> {ok, [{c["id"], why} | bad]}
          end
        end)

      {:ok, %{filled: Enum.reverse(ok), errors: Enum.reverse(bad)}}
    end
  end

  @doc "An edge answer for command `id`. A repeat of a final answer is `{:ok, :duplicate}` (issue 3)."
  def result(rstore, edge, id, status, result) do
    state = if status in ["applied", "done", "ok"], do: "done", else: "failed"
    Requests.result(rstore, owner(edge), {@kind, id}, state, result, if(state == "failed", do: to_string(status)))
  end

  @doc """
  Rollback (spec c13): the old command map, rebuilt as the log's commands with every final record applied as
  its result. Pending entries are those to push again the old way.
  """
  def old_queue(cmd_store, rstore, edge) do
    with {:ok, map} <- CmdLog.load(cmd_store, edge) do
      {:ok, rebuild(map, rstore)}
    end
  end

  defp delivered(%{"status" => "pending"} = c, %Record{} = r) do
    if Record.final?(r),
      do: CmdLog.done(c, %{"status" => old_status(r), "result" => r.data["result"]}, r.updated_ms),
      else: c
  end

  defp delivered(c, _), do: c

  defp old_status(%Record{state: "done"}), do: "applied"
  defp old_status(%Record{reason: r}) when is_binary(r) and r != "", do: r
  defp old_status(_), do: "failed"

  @doc "Shadow mode: the old map (returned as is), compared with the records view by id and status."
  def shadow(cmd_store, rstore, edge) do
    with {:ok, old} <- CmdLog.load(cmd_store, edge) do
      {:ok, Shadow.run(@kind, topic(edge), old, fn -> records_view(old, rstore) end, normalize: &status_view/1)}
    end
  end

  # Built from the records alone: a log command with no record is `missing`, an open record `pending`.
  defp records_view(old, rstore) do
    Map.new(old, fn {id, c} ->
      status =
        case Requests.get(rstore, @kind, id) do
          nil -> if c["status"] == "pending", do: "missing", else: c["status"]
          %Record{} = r -> if Record.final?(r), do: old_status(r), else: "pending"
        end

      {id, %{"status" => status}}
    end)
  end

  defp rebuild(old, rstore), do: Map.new(old, fn {id, c} -> {id, delivered(c, Requests.get(rstore, @kind, id))} end)

  defp status_view(map) when is_map(map), do: Map.new(map, fn {id, c} -> {id, c["status"]} end)
  defp status_view(other), do: other
end
