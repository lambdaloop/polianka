defmodule Polianka.Root.AskRouting do
  @moduledoc """
  Where Lili's answer to an ask goes (port of root.ts deliverAnswer). Pure: returns a route the
  Root.Server carries out. Ask fields (string keys, as asks.jsonl): `id`, `session`,
  `irreversible_class`, `audit`, `gate` (`%{"module" => ...}` for module gates), `action`,
  `recovery`, `takeaway`. `ctx`:

    * `root_sid` - the manager's session id
    * `children` - `%{sid => %{"restart_pending" => bool}}` (sessions this topic knows)
    * `manager_idle` - whether the manager is idle (answer is a follow-up, else a steer)
    * `extra` - optional `fn kind, ask, ans -> text | nil` for the guard/module hooks
      (`:audit`, `:module_gate`, `:gate`, `:pre_approval`), owned by other lanes

  Routes:

    * `{:handler, :actions | :access | :recovery | :sandbox, ask, ans}` - a runtime handler applies it
    * `{:manager, text, deliver_as}` - `deliver_as` is `"follow_up"` or `"steer"`
    * `{:child, sid, text}` - to the session that asked
    * `{:hold, sid, text}` - the session restarts (module gate): queue it as a pending input
    * `{:unknown, sid}` - kept in asks.jsonl, logged
  """

  def route(ask, text, ans, ctx) do
    case ask["irreversible_class"] do
      "action" -> {:handler, :actions, ask, ans}
      "access" -> {:handler, :access, ask, ans}
      cls -> ask |> note_text(text, ans, ctx, cls) |> target(ask, ans, ctx, cls)
    end
  end

  # the text to deliver and whether the asker restarts (hold) instead of getting it now
  defp note_text(ask, text, ans, ctx, cls) do
    sid = ask["session"]
    kids = ctx[:children] || %{}
    extra = ctx[:extra] || fn _, _, _ -> nil end
    add = fn t, e -> if e in [nil, ""], do: t, else: t <> "\n" <> e end

    cond do
      # the stored (projected) card has no "audit" key, only gate.module == "audit"
      Polianka.Root.Audit.audit(ask) ->
        moved = extra.(:audit, ask, ans)

        t =
          text <>
            if(ans["option"] in ["revert", "worktree"],
              do: "\nThe root reverted those files in the checkout.",
              else: ""
            )

        t =
          if moved,
            do: t <> " The change was moved to worktree #{moved} (dev/worktrees/#{moved}); continue there.",
            else: t

        {t, false}

      is_map(ask["gate"]) and ask["gate"]["module"] ->
        t = add.(text, extra.(:module_gate, ask, ans))
        rec = if sid != ctx[:root_sid], do: kids[sid]
        {t, !!(rec && (rec["restart_pending"] || rec["restarting"]))}

      is_map(ask["gate"]) ->
        {add.(text, extra.(:gate, ask, ans)), false}

      ask["action"] && to_string(cls) in ["data_delete", "publish", "upload"] ->
        {add.(text, extra.(:pre_approval, ask, ans)), false}

      true ->
        {text, false}
    end
  end

  defp target({text, hold?}, ask, ans, ctx, cls) do
    sid = ask["session"]
    root = ctx[:root_sid]
    kids = ctx[:children] || %{}

    cond do
      hold? -> {:hold, sid, text}
      ask["recovery"] -> {:handler, :recovery, ask, ans}
      cls == "sandbox_unavailable" -> {:handler, :sandbox, ask, ans}
      sid != root and Map.has_key?(kids, sid) -> {:child, sid, text}
      sid != root -> {:unknown, sid}
      true -> {:manager, text, if(ctx[:manager_idle] == false, do: "steer", else: "follow_up")}
    end
  end
end
