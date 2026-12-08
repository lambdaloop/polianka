defmodule PoliankaWeb.Actions.Recovery do
  @moduledoc """
  Result rejection, ledger confirmation, watch checks and the model list read.
  """
  alias PoliankaWeb.Actions.{Cmd, Sessions}
  alias PoliankaWeb.Read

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
