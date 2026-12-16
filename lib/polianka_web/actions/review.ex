defmodule PoliankaWeb.Actions.Review do
  @moduledoc """
  Results, assumptions, ledger, watches and the inbox.
  """
  alias PoliankaWeb.Actions.{Cmd, Topics}
  alias PoliankaWeb.Read

  @ledger_types ~w(fact agreement decision policy)
  @continue_text "Resume your task. Your last turn stopped on ~s."

  @spec accept_result(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def accept_result(rid, opts \\ []), do: Topics.review_result(rid, "accepted", opts)

  @doc "Ask for an independent review (TS /request-review): `request_review {result, model?, focus?}`."
  @spec request_review(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def request_review(rid, opts \\ []) do
    args = for k <- [:model, :focus], v = Cmd.blank(opts[k]), into: %{"result" => rid}, do: {to_string(k), v}
    with {:ok, tid} <- result_topic(rid, opts), do: Cmd.root_cmd(tid, "request_review", args, opts)
  end

  def result_topic(rid, opts) do
    with {:ok, tid} <- Cmd.need_topic(opts), {:ok, _} <- Cmd.find_row(tid, "results", rid, opts), do: {:ok, tid}
  end

  @doc "Withdraw an open ask (TS /api/asks/{aid}/withdraw): `answer_ask {ask, withdraw: true}` to the asking session."
  @spec withdraw_ask(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def withdraw_ask(aid, opts \\ []) do
    with {:ok, ask} <- Read.ask(aid, opts),
         do: Cmd.cmd(ask["topic"] || opts[:topic], ask["node"], "answer_ask", %{"ask" => aid, "withdraw" => true}, opts)
  end

  @doc "Keep an assumption (TS /api/assumptions/{lid}/keep): ledger append status confirm. Needs `topic:`."
  @spec keep_assumption(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def keep_assumption(lid, opts \\ []) do
    with {:ok, t} <- Cmd.ledger_target(lid, opts),
         do:
           Cmd.ledger_cmd(
             t["topic"],
             "append",
             Map.merge(%{"kind" => "status", "target" => lid, "op" => "confirm"}, Cmd.by_human()),
             opts
           )
  end

  @doc "Override an assumption (TS /override): an agreement superseding it, from `option:` (its id) or `text:`. Needs `topic:`."
  @spec override_assumption(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def override_assumption(lid, opts \\ []) do
    with {:ok, t} <- Cmd.ledger_target(lid, opts) do
      f = Cmd.fields(t)
      os = Map.new(List.wrap(f["options"]), &{to_string(&1["id"]), &1})
      opt = opts[:option]
      text = String.trim(opts[:text] || "")

      text =
        if text == "" and opt != nil and Map.has_key?(os, to_string(opt)),
          do: "#{f["question"] || t["text"]} → #{os[to_string(opt)]["label"]}",
          else: text

      if text == "" do
        {:error, {:bad_arg, "option or text required"}}
      else
        text = String.slice(text, 0, 300)

        e =
          %{
            "kind" => "entry",
            "type" => "agreement",
            "topic" => t["topic"],
            "text" => text,
            "supersedes" => lid,
            "status" => "active",
            "links" => [%{"kind" => "ledger", "ref" => lid}],
            "fields" => %{"decision" => text, "decided_by" => "human", "option" => opt}
          }
          |> Map.merge(Cmd.by_human())

        Cmd.ledger_cmd(t["topic"], "supersede", e, opts)
      end
    end
  end

  @doc "Supersede a ledger entry with new text (TS /api/ledger/{eid}/supersede). opts `body:`, `reason:`, `topic:`."
  @spec supersede_ledger(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def supersede_ledger(eid, text, opts \\ []) do
    text = (text || "") |> String.split() |> Enum.join(" ")

    with {:ok, t} <- Cmd.ledger_target(eid, opts) do
      if text == "" or String.length(text) > 300 do
        {:error, {:bad_arg, "text must be 1–300 chars"}}
      else
        f = Cmd.fields(t)
        f = if t["type"] == "policy" and Map.has_key?(f, "verbatim"), do: Map.put(f, "verbatim", text), else: f

        e =
          %{
            "kind" => "entry",
            "type" => t["type"],
            "topic" => t["topic"],
            "text" => text,
            "body" => if(opts[:body] != nil, do: opts[:body], else: t["body"]),
            "tags" => Cmd.dec(t["tags"]) || [],
            "links" => Cmd.dec(t["links"]) || [],
            "thread" => t["thread"],
            "scope" => Cmd.dec(t["scope"]),
            "fields" => f,
            "supersedes" => eid,
            "supersede_reason" => Cmd.blank(opts[:reason]),
            "status" => "active"
          }
          |> Map.merge(Cmd.by_human())

        Cmd.ledger_cmd(t["topic"], "supersede", e, opts)
      end
    end
  end

  @doc "Ledger status op (TS /api/ledger/{eid}/status): revert | pin | unpin | confirm | reject. opts `note:`, `topic:`."
  @spec ledger_status(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def ledger_status(eid, op, opts \\ []) do
    if op in ~w(revert pin unpin confirm reject) do
      with {:ok, t} <- Cmd.ledger_target(eid, opts) do
        rec = %{"kind" => "status", "target" => eid, "op" => op, "note" => Cmd.blank(opts[:note])}
        Cmd.ledger_cmd(t["topic"], if(op == "revert", do: "revert", else: "append"), rec, opts)
      end
    else
      {:error, {:bad_arg, "op must be revert|pin|unpin|confirm|reject"}}
    end
  end

  @doc "Revoke a policy (TS /api/policies/{pid}/revoke): a grant's policy → `grant {op: revoke}`, else ledger revert. Needs `topic:`."
  @spec revoke_policy(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def revoke_policy(pid, opts \\ []) do
    with {:ok, t} <- Cmd.ledger_target(pid, opts) do
      if Cmd.fields(t)["role"] == "grant" or t["role"] == "grant",
        do: Cmd.root_cmd(t["topic"], "grant", %{"op" => "revoke", "policy" => pid}, opts),
        else:
          Cmd.ledger_cmd(
            t["topic"],
            "revert",
            %{"kind" => "status", "target" => pid, "op" => "revert", "note" => Cmd.blank(opts[:note])},
            opts
          )
    end
  end

  @doc "Reset a guard group (TS /api/topics/{tid}/guards/{group}/reset): `watch_ctl {guard, op: reset_guard}` to the root."
  @spec reset_guard(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def reset_guard(tid, group, opts \\ []),
    do: Cmd.root_cmd(tid, "watch_ctl", %{"guard" => group, "op" => "reset_guard"}, opts)

  @doc "Resolve an intent (TS /api/intents/{iid}/resolve): verdict happened | did_not_happen | unknown; to its owner, else the root. Needs `topic:`."
  @spec resolve_intent(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def resolve_intent(iid, verdict, opts \\ []) do
    with {:ok, tid} <- Cmd.need_topic(opts), {:ok, i} <- Cmd.find_row(tid, "intents", iid, opts) do
      if verdict in ~w(happened did_not_happen unknown) do
        with {:ok, node} <- Cmd.owner_or_root(tid, i["node"], opts),
             do:
               Cmd.cmd(
                 tid,
                 node,
                 "intent_resolve",
                 %{"intent" => iid, "verdict" => verdict, "note" => opts[:note] || ""},
                 opts
               )
      else
        {:error, {:bad_arg, "verdict must be happened|did_not_happen|unknown"}}
      end
    end
  end

  @doc "Add a ledger entry as Lili (TS POST /api/topics/{tid}/ledger): `text` 1-300 chars, opts `type:` (fact), `body:`."
  @spec add_ledger(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def add_ledger(tid, text, opts \\ []) do
    text = (text || "") |> String.split() |> Enum.join(" ")
    type = Cmd.blank(opts[:type]) || "fact"

    cond do
      text == "" or String.length(text) > 300 ->
        {:error, {:bad_arg, "text must be 1–300 chars (move detail to body)"}}

      type not in @ledger_types ->
        {:error, {:bad_arg, "type must be " <> Enum.join(@ledger_types, "|")}}

      true ->
        f = if type == "policy", do: %{"effect" => "prefer", "match" => %{}}, else: %{}

        e =
          %{
            "kind" => "entry",
            "type" => type,
            "topic" => tid,
            "text" => text,
            "body" => Cmd.blank(opts[:body]),
            "tags" => [],
            "status" => "active",
            "fields" => f
          }
          |> Map.merge(Cmd.by_human())

        Cmd.ledger_cmd(tid, "append", e, opts)
    end
  end

  @doc "Remove a watch (TS watches page Remove): `watch_ctl {watch, op: remove}` to its owner, else the root. Needs `topic:`."
  @spec remove_watch(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def remove_watch(wid, opts \\ []),
    do:
      watch_ctl(
        wid,
        %{"op" => "remove", "reason" => Cmd.blank(opts[:reason]) || "removed by #{Polianka.Human.agent()}"},
        opts
      )

  @doc "Edit a watch's schedule (TS watches page Edit): `watch_ctl {watch, op: edit, patch}`; patch keys every | timeout | max_runtime."
  @spec edit_watch(String.t(), map, keyword) :: PoliankaWeb.Actions.cmd_result()
  def edit_watch(wid, patch, opts \\ []) when is_map(patch) do
    p = for {k, v} <- patch, k in ~w(every timeout max_runtime), v = Cmd.blank(v), into: %{}, do: {k, v}

    if p == %{},
      do: {:error, {:bad_arg, "nothing to change"}},
      else: watch_ctl(wid, %{"op" => "edit", "patch" => p}, opts)
  end

  defp watch_ctl(wid, args, opts) do
    with {:ok, tid} <- Cmd.need_topic(opts),
         {:ok, ws} <- Read.table(tid, "watches", opts),
         {:ok, root} <- Cmd.root_of(tid, opts) do
      owner = Enum.find_value(ws, &(&1["id"] == wid && &1["owner"])) || root
      Cmd.cmd(tid, owner, "watch_ctl", Map.put(args, "watch", wid), opts)
    end
  end

  @doc "Continue after a turn error (TS /api/inbox/{iid}/continue): a follow_up to the item's session. Needs `topic:`."
  @spec continue_inbox(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def continue_inbox(iid, opts \\ []) do
    with {:ok, tid} <- Cmd.need_topic(opts), {:ok, it} <- Cmd.find_row(tid, "inbox_items", iid, opts) do
      cond do
        it["source_type"] != "turn_error" or not is_binary(it["node"]) ->
          {:error, {:bad_arg, "not a stopped turn"}}

        it["state"] != "open" ->
          {:error, {:refused, "the session already carried on; nothing was sent"}}

        true ->
          label = Cmd.blank(it["takeaway"]) || "an error"
          text = :io_lib.format(@continue_text, [label]) |> IO.iodata_to_binary()

          Cmd.cmd(
            tid,
            it["node"],
            "rpc",
            %{"rpc" => %{"type" => "follow_up", "message" => text}},
            Keyword.put(opts, :idem_key, "continue:#{iid}:#{it["node"]}")
          )
      end
    end
  end

  @doc "Dismiss an inbox item for Lili (TS /api/inbox/{iid}/dismiss). Open asks can only be snoozed. Needs `topic:`."
  @spec dismiss_inbox(String.t(), keyword) :: {:ok, String.t()} | {:error, term}
  def dismiss_inbox(iid, opts \\ []) do
    with {:ok, tid} <- Cmd.need_topic(opts), {:ok, it} <- Cmd.find_row(tid, "inbox_items", iid, opts) do
      if it["source_type"] == "ask" and it["state"] == "open",
        do: {:error, {:refused, "open asks can be snoozed but not dismissed"}},
        else:
          (
            PoliankaWeb.InboxLive.Human.dismiss(iid)
            {:ok, iid}
          )
    end
  end

  @doc "Snooze an inbox item (TS /api/inbox/{iid}/snooze): opts `hours:` (1). Needs `topic:`."
  @spec snooze_inbox(String.t(), keyword) :: {:ok, String.t()} | {:error, term}
  def snooze_inbox(iid, opts \\ []) do
    h = opts[:hours] || 1

    with {:ok, tid} <- Cmd.need_topic(opts), {:ok, _} <- Cmd.find_row(tid, "inbox_items", iid, opts) do
      if is_number(h) and h > 0,
        do:
          (
            PoliankaWeb.InboxLive.Human.snooze(iid, System.os_time(:second) + round(h * 3600))
            {:ok, iid}
          ),
        else: {:error, {:bad_arg, "hours must be a positive number"}}
    end
  end
end
