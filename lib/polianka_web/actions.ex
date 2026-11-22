defmodule PoliankaWeb.Actions do
  @moduledoc """
  Write side of the LiveView hub (docs/phase3.md, lane L3d). Each action maps to a topic command
  (same ops/args as the Python hub's web handlers) and returns `{:ok, command_id} | {:error, reason}`.
  Commands are recorded with `actor: "human"`, `via: "web"`. `idem:` dedups retried clicks.

  Errors: `:not_found`, `:offline_node` (non-queueable op while the node is offline), `:target_complete`
  (send to a completed session), `:timeout`, `{:bad_arg, msg}`.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Read

  @type cmd_result :: {:ok, String.t()} | {:error, term}

  @doc "Send text. `mode:` :send (prompt, steers when streaming) | :steer | :follow_up. `reopen: true` reopens a completed session with the text."
  @spec send(String.t(), String.t(), keyword) :: cmd_result
  def send(nid, text, opts \\ []) when is_binary(text) do
    with {:ok, s} <- Read.node(nid, opts) do
      cond do
        String.trim(text) == "" ->
          {:error, {:bad_arg, "empty message"}}

        s["status"] == "complete" and opts[:reopen] ->
          cmd(s["topic"], nid, "reopen_session", %{"node" => nid, "text" => text}, opts)

        s["status"] == "complete" ->
          {:error, :target_complete}

        true ->
          type =
            case Keyword.get(opts, :mode, :send) do
              :send -> "prompt"
              :steer -> "steer"
              :follow_up -> "follow_up"
            end

          rpc = %{"type" => type, "message" => text}
          rpc = if type == "prompt", do: Map.put(rpc, "streamingBehavior", "steer"), else: rpc
          cmd(s["topic"], nid, "rpc", %{"rpc" => rpc}, opts)
      end
    end
  end

  @spec abort(String.t(), keyword) :: cmd_result
  def abort(nid, opts \\ []), do: node_cmd(nid, "rpc", %{"rpc" => %{"type" => "abort"}}, opts)

  @doc "Answer an ask. `answer`: option string, `%{\"text\" => ..}`, `%{\"option\" => ..}` or `%{\"answers\" => ..}`. Needs `topic:` or `node:` opt."
  @spec answer_ask(String.t(), term, keyword) :: cmd_result
  def answer_ask(aid, answer, opts \\ []) do
    with {:ok, ask} <- Read.ask(aid, opts) do
      args =
        case answer do
          %{} = m -> Map.take(m, ["option", "text", "answers"])
          s when is_binary(s) ->
            case option_id(ask["options"] || [], s) do
              nil -> %{"text" => s}
              id -> %{"option" => id}
            end
        end

      cond do
        ask["status"] != "open" -> {:error, :not_open}
        args == %{} -> {:error, {:bad_arg, "empty answer"}}
        true -> cmd(ask["topic"] || opts[:topic], ask["node"], "answer_ask", Map.put(args, "ask", aid), opts)
      end
    end
  end

  # Options are plain strings or %{"id", "label"} maps (access, action and start cards):
  # a button may send either the id or the label; the root expects the id.
  defp option_id(opts, s) do
    Enum.find_value(opts, fn
      o when is_binary(o) -> if o == s, do: o
      %{"id" => id} = o when is_binary(id) -> if id == s or o["label"] == s, do: id
      _ -> nil
    end)
  end

  @doc "Switch model (`\"provider/id\"`, nil keeps it) and/or thinking effort (nil keeps it)."
  @spec set_model(String.t(), String.t() | nil, String.t() | nil, keyword) :: cmd_result
  def set_model(nid, model, effort, opts \\ []) do
    rpc =
      case {model, effort} do
        {nil, nil} ->
          nil

        {nil, lvl} ->
          %{"type" => "set_thinking_level", "level" => lvl}

        {m, lvl} ->
          {prov, id} =
            case String.split(m, "/", parts: 2) do
              [p, i] -> {p, i}
              [i] -> {nil, i}
            end

          %{"type" => "set_model", "provider" => prov, "modelId" => id}
          |> then(&if lvl, do: Map.put(&1, "level", lvl), else: &1)
      end

    if rpc, do: node_cmd(nid, "rpc", %{"rpc" => rpc}, opts), else: {:error, {:bad_arg, "nothing to set"}}
  end

  @doc "Complete a session. opts: `outcome:`, `when:` \"now\" | \"after_turn\" (default), `children:` \"complete\" | \"keep\"."
  @spec complete(String.t(), keyword) :: cmd_result
  def complete(nid, opts \\ []) do
    args =
      %{"node" => nid, "when" => opts[:when] || "after_turn", "children" => opts[:children] || "complete"}
      |> then(&if opts[:outcome], do: Map.put(&1, "outcome", opts[:outcome]), else: &1)

    node_cmd(nid, "complete_session", args, opts)
  end

  @doc "Adopt a manager proposal (`pr_...`). Needs `topic:` opt."
  @spec adopt(String.t(), keyword) :: cmd_result
  def adopt(pid, opts \\ []), do: root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "adopted"}, opts)

  @spec resume(String.t(), keyword) :: cmd_result
  def resume(nid, opts \\ []), do: node_cmd(nid, "resume", %{"node" => nid, "reason" => "manual"}, opts)

  @spec kill(String.t(), keyword) :: cmd_result
  def kill(nid, opts \\ []), do: node_cmd(nid, "kill", %{"node" => nid}, opts)

  @spec reopen(String.t(), keyword) :: cmd_result
  def reopen(nid, opts \\ []) do
    args = if t = opts[:text], do: %{"node" => nid, "text" => t}, else: %{"node" => nid}
    node_cmd(nid, "reopen_session", args, opts)
  end

  @doc "Reject a manager proposal. Needs `topic:` opt."
  @spec reject_proposal(String.t(), keyword) :: cmd_result
  def reject_proposal(pid, opts \\ []),
    do: root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "rejected"}, opts)

  @doc "Defer a manager proposal. Needs `topic:` opt."
  @spec defer_proposal(String.t(), keyword) :: cmd_result
  def defer_proposal(pid, opts \\ []),
    do: root_cmd(opts[:topic], "proposal_resolve", %{"proposal" => pid, "outcome" => "deferred"}, opts)

  @archivable ~w(complete stopped)

  @doc """
  Archive a session (handled by the hub, like the TS hub's D53 archive_session): only complete or
  stopped sessions, never the manager. Returns `{:ok, %{"node" => nid, "archived" => true}}`.
  """
  @spec archive(String.t(), keyword) :: {:ok, map} | {:error, term}
  def archive(nid, opts \\ []), do: set_archived(nid, true, opts)

  @spec unarchive(String.t(), keyword) :: {:ok, map} | {:error, term}
  def unarchive(nid, opts \\ []), do: set_archived(nid, false, opts)

  defp set_archived(nid, on, opts) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, rows} <- Read.table(tid, "sessions", opts),
         %{} = s <- Enum.find(rows, &(&1["id"] == nid)) || {:error, :not_found},
         :ok <- archivable(s, on) do
      archived? = s["archived_at"] not in [nil, ""]

      if on != archived? do
        type = if on, do: "session.archived", else: "session.unarchived"
        word = if on, do: "archived", else: "unarchived"

        ev = %{
          "type" => type,
          "node" => nid,
          "takeaway" => "session #{s["name"] || nid} #{word}",
          "payload" => %{"node" => nid, "topic" => tid, "actor" => "human", "via" => "web"}
        }

        case safe(fn -> Topic.append(tid, [ev], t) end) do
          {:ok, _} -> {:ok, %{"node" => nid, "archived" => on}}
          {:error, e} -> {:error, e}
          other -> {:error, other}
        end
      else
        {:ok, %{"node" => nid, "archived" => on}}
      end
    end
  end

  defp archivable(_s, false), do: :ok
  defp archivable(%{"is_root" => r}, true) when r in [true, 1], do: {:error, :manager_cannot_archive}
  defp archivable(%{"status" => st}, true) when st in @archivable, do: :ok
  defp archivable(_, true), do: {:error, :live_session}

  @doc "Reject a result. Needs `topic:` opt."
  @spec reject_result(String.t(), String.t() | nil, keyword) :: cmd_result
  def reject_result(rid, reason, opts \\ []),
    do: root_cmd(opts[:topic], "review_result", %{"result" => rid, "status" => "rejected", "note" => reason}, opts)

  @doc "Confirm a ledger entry. Needs `topic:` opt."
  @spec confirm_ledger(String.t(), keyword) :: cmd_result
  def confirm_ledger(eid, opts \\ []),
    do:
      root_cmd(opts[:topic], "ledger", %{"op" => "append", "entry" => %{"kind" => "status", "target" => eid, "op" => "confirm"}}, opts)

  @doc "Check a watch now. Needs `topic:` opt; addressed to the watch owner (else root)."
  @spec check_watch(String.t(), keyword) :: cmd_result
  def check_watch(wid, opts \\ []) do
    tid = opts[:topic]

    with true <- is_binary(tid) || {:error, {:bad_arg, "topic: required"}},
         {:ok, ws} <- Read.table(tid, "watches", opts),
         {:ok, root} <- root_of(tid, opts) do
      owner = Enum.find_value(ws, &(&1["id"] == wid && &1["owner"])) || root
      cmd(tid, owner, "watch_ctl", %{"watch" => wid, "op" => "check_now"}, opts)
    end
  end

  @doc false
  # used by Read.models/2: root rpc get_available_models, waits for the answer
  def list_models(tid, refresh, t) do
    rpc = if refresh, do: %{"type" => "get_available_models", "refresh" => true}, else: %{"type" => "get_available_models"}

    with {:ok, id} <- root_cmd(tid, "rpc", %{"rpc" => rpc}, timeout: t) do
      case safe(fn -> Topic.await_command(tid, id, t) end) do
        {:ok, %{"status" => "ok"} = c} -> {:ok, get_in(c, ["result", "models"]) || get_in(c, ["result", "data", "models"]) || []}
        {:ok, %{} = c} -> {:error, c["error"] || c["status"]}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  # ------------------------------------------------------------------ plumbing

  defp node_cmd(nid, op, args, opts) do
    with {:ok, tid} <- Read.topic_of(nid, Read.timeout(opts)), do: cmd(tid, nid, op, args, opts)
  end

  defp root_cmd(tid, op, args, opts) when is_binary(tid) do
    with {:ok, root} <- root_of(tid, opts), do: cmd(tid, root, op, args, opts)
  end

  defp root_cmd(_, _, _, _), do: {:error, {:bad_arg, "topic: required"}}

  defp root_of(tid, opts) do
    with {:ok, ts} <- Read.table(tid, "topics", opts) do
      case Enum.find(ts, &(&1["id"] == tid)) do
        %{"root_session" => r} when is_binary(r) -> {:ok, r}
        _ -> {:error, :not_found}
      end
    end
  end

  defp cmd(tid, node, op, args, opts) do
    t = Read.timeout(opts)

    with {:ok, _} <- Read.ensure_topic(tid, t) do
      c = %{"op" => op, "args" => args, "node" => node, "actor" => "human", "via" => "web", "idem_key" => opts[:idem]}

      case safe(fn -> Topic.command(tid, c, t) end) do
        {:ok, %{"id" => id}} -> {:ok, id}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp safe(f) do
    f.()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, r}}
  end
end
