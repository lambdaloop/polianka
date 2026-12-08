defmodule PoliankaWeb.Actions.Recovery do
  @moduledoc """
  Recovery of a stuck session, result rejection, ledger confirmation and watch checks.
  """
  alias PoliankaWeb.Actions.{Cmd, Sessions}
  alias PoliankaWeb.Read

  def latest_event(tid, type) do
    case Polianka.Config.get(:test_recovery_latest_event) do
      f when is_function(f, 2) ->
        f.(tid, type)

      _ ->
        alias Polianka.EventStore.{Reader, Sql}
        cols = Enum.join(Sql.event_cols(), ", ")
        sql = "SELECT #{cols} FROM events WHERE topic = ?1 AND type = ?2 ORDER BY rowid DESC LIMIT 1"

        try do
          case Reader.q(Polianka.Topic.store_name(), sql, [tid, type], 5_000) do
            {:ok, [r | _]} -> {:ok, Reader.decode(r)}
            {:ok, []} -> {:ok, nil}
            e -> e
          end
        catch
          _, e -> {:error, inspect(e)}
        end
    end
  end

  @doc """
  One recovery checklist row (TS recovery_row): `"resume"`, `"resume_idle"` or `"kill"` session `nid`.
  Nothing acts without a tap.
  """
  @spec recovery_row(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def recovery_row(nid, action, opts \\ [])
  def recovery_row(nid, "resume", opts), do: Cmd.node_cmd(nid, "resume", %{"node" => nid, "reason" => "recovery"}, opts)

  def recovery_row(nid, "resume_idle", opts),
    do: Cmd.node_cmd(nid, "resume", %{"node" => nid, "reason" => "recovery", "idle" => true}, opts)

  def recovery_row(nid, "kill", opts), do: Cmd.node_cmd(nid, "kill", %{"node" => nid}, opts)
  def recovery_row(_, _, _), do: {:error, {:bad_arg, "action: resume|resume_idle|kill"}}

  @doc """
  Recovery checklist "Apply now" (TS recovery_apply): re-run the commit of an approved fix whose commit
  was interrupted. Only `kind` `"fix"`; goes to `node:` opt or the topic's manager.
  """
  @spec recovery_apply(String.t(), String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def recovery_apply(tid, kind, ref, opts \\ [])

  def recovery_apply(tid, "fix", ref, opts) when is_binary(tid) and is_binary(ref) and ref != "" do
    with {:ok, node} <- if(is_binary(opts[:node]), do: {:ok, opts[:node]}, else: Cmd.root_of(tid, opts)),
         do: Cmd.cmd(tid, node, "recovery_apply", %{"node" => node, "kind" => "fix", "ref" => ref}, opts)
  end

  def recovery_apply(_, _, _, _), do: {:error, {:bad_arg, "kind must be fix, with a ref"}}

  @doc "Reject a result. Needs `topic:` opt."
  @spec reject_result(String.t(), String.t() | nil, keyword) :: PoliankaWeb.Actions.cmd_result()
  def reject_result(rid, reason, opts \\ []),
    do: Cmd.root_cmd(opts[:topic], "review_result", %{"result" => rid, "status" => "rejected", "note" => reason}, opts)

  @doc "Confirm a ledger entry. Needs `topic:` opt."
  @spec confirm_ledger(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def confirm_ledger(eid, opts \\ []),
    do:
      Cmd.root_cmd(
        opts[:topic],
        "ledger",
        %{"op" => "append", "entry" => %{"kind" => "status", "target" => eid, "op" => "confirm"}},
        opts
      )

  @doc "Check a watch now. Needs `topic:` opt; addressed to the watch owner (else root)."
  @spec check_watch(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def check_watch(wid, opts \\ []) do
    tid = opts[:topic]

    with true <- is_binary(tid) || {:error, {:bad_arg, "topic: required"}},
         {:ok, ws} <- Read.table(tid, "watches", opts),
         {:ok, root} <- Cmd.root_of(tid, opts) do
      owner = Enum.find_value(ws, &(&1["id"] == wid && &1["owner"])) || root
      Cmd.cmd(tid, owner, "watch_ctl", %{"watch" => wid, "op" => "check_now"}, opts)
    end
  end

  @doc false
  # used by Read.models/2: rpc get_available_models to the session itself (TS answers a jcode child from its own host,
  # a pi child from the root registry), else the root; waits for the answer. A done command carries it under "data".
  def list_models(tid, refresh, t, node \\ nil) do
    rpc =
      if refresh, do: %{"type" => "get_available_models", "refresh" => true}, else: %{"type" => "get_available_models"}

    sent =
      if is_binary(node),
        do: Cmd.cmd(tid, node, "rpc", %{"rpc" => rpc}, timeout: t),
        else: Cmd.root_cmd(tid, "rpc", %{"rpc" => rpc}, timeout: t)

    with {:ok, id} <- sent do
      case Cmd.safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        {:ok, %{"status" => s} = c} when s in ["ok", "applied"] ->
          answer_models(c)

        {:ok, %{"status" => s} = c} when s in ["queued", "sent", "pending", nil] ->
          {:error, c["error"] || :no_answer}

        {:ok, %{} = c} ->
          {:error, c["error"] || c["status"]}

        {:error, e} ->
          {:error, e}

        other ->
          {:error, other}
      end
    end
  end

  @doc false
  # the node's answer to get_available_models: its model list, or a refusal with the reason (accepted false). An
  # answer with no models, or no list at all, is an error too, so an empty picker always says why
  def answer_models(c) do
    reply = c["data"] || c["result"]

    case Sessions.catalog_of(c["data"]) || Sessions.catalog_of(c["result"]) do
      [_ | _] = models ->
        {:ok, models}

      [] ->
        {:error, "jcode listed no models"}

      nil ->
        refusal(reply)
    end
  end

  defp refusal(%{"accepted" => false} = reply), do: {:error, reply["error"] || "jcode refused the model list"}
  # a runtime that queued the read (an older node answers so when it is busy) has no list yet
  defp refusal(%{"queued" => true}), do: {:error, "jcode did not answer the model list in time, try again"}
  defp refusal(_), do: {:error, "jcode's answer had no model list"}
end
