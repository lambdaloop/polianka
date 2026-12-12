defmodule Polianka.Tools.Hub.Asks do
  @moduledoc """
  `hub_ask` and `hub_ask_cancel`: question validation, open-ask limits and assumption withdrawal.
  """

  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.Lookup
  import Polianka.Tools.Hub.Common

  @agent_irreversible ~w(data_delete publish upload)

  @reserved_irreversible %{
    "build_spec" => "hub_spec",
    "fix_diff" => "hub_fix",
    "treevee_launch" => "hub_treevee",
    "access" => "hub_access_request",
    "action" => "hub_action",
    "gate" => "the guard",
    "start" => "hub_spawn"
  }

  @mid_work_blocking "hub_ask: mid_work: a question in the middle of the work is non-blocking: set blocking false, give recommended and say in meanwhile what you do until it is answered"
  @mid_work_meanwhile "hub_ask: mid_work: meanwhile: say what you do until Lili answers (a question in the middle of the work never stops you)"

  # hub_ask (asks.ts create): ask.created
  @doc false
  def hub_ask(a, ctx) do
    mid = mid_work?(a, ctx)

    cond do
      blank?(a["takeaway"]) ->
        {:error, "hub_ask: takeaway is required"}

      mid and a["blocking"] not in [nil, false, "false"] ->
        {:error, @mid_work_blocking}

      mid and blank?(a["meanwhile"]) ->
        {:error, @mid_work_meanwhile}

      true ->
        a = if mid, do: Map.put(a, "blocking", false), else: a

        case ask_errors(a, ctx) do
          # R13: no presence modes; every ask opens a card (Root.LateConversion goes ahead after 10 min)
          [] -> build_ask(a, ctx)
          errs -> {:error, "hub_ask: " <> Enum.join(errs, "; ")}
        end
    end
  end

  @doc """
  A question in the middle of the work: a turn after the session's first, not one Lili started. The topic
  manager, together-pace sessions and irreversible asks are exempt. Such an ask is allowed but never blocks:
  `blocking` defaults to false (true is refused), and `meanwhile` and a recommendation are required.
  """
  def mid_work?(a, ctx) do
    settled?(ctx[:last_settled_at]) and ctx[:actor] != "human" and not is_binary(a["irreversible_class"]) and
      not root?(ctx) and pace(ctx) != "together"
  end

  defp settled?(at), do: is_integer(at) or (is_binary(at) and at != "")

  defp pace(ctx) do
    case Lookup.get(ctx, "sessions", ctx.session) do
      %{"settings" => %{"pace" => p}} -> p
      _ -> nil
    end
  end

  @doc false
  def hub_ask_cancel(a, ctx) do
    case Lookup.get(ctx, "ledger_entries", to_string(a["id"])) do
      %{"type" => "assumption"} = l -> withdraw_assumption(l, a, ctx)
      _ -> cancel_ask(a, ctx)
    end
  end

  defp build_ask(a, ctx) do
    id = oid(ctx, "a")

    ask =
      a
      |> Map.take(~w(kind takeaway body options questions allow_partial recommended evidence irreversible_class
                     blocking meanwhile allow_free_text supersedes unblocks reversible files risk))
      |> Map.merge(%{
        "id" => id,
        "node" => ctx.session,
        "session" => ctx.session,
        "status" => "open",
        "created_at" => ctx.ts
      })
      |> Map.put_new("kind", "question")
      # the hub_ask tool call this card came from (bugs.md #6): never a pending jcode ask
      |> then(fn x -> if is_binary(ctx[:call_id]), do: Map.put(x, "call_id", ctx[:call_id]), else: x end)
      |> Map.put_new("blocking", true)

    ask = route_to_manager(ask, ctx)
    events = [ev(ctx, 0, "ask.created", ask, a["takeaway"])]

    events =
      if a["supersedes"] && open_ask?(ctx, a["supersedes"]),
        do: [ev(ctx, 1, "ask.cancelled", %{"ask" => a["supersedes"], "reason" => "superseded by #{id}"}) | events],
        else: events

    blocking = ask["blocking"] != false

    ok(
      events,
      "Ask #{id} is open#{if blocking, do: " (blocking): end your turn; the answer arrives as a message", else: "; carry on meanwhile"}.",
      %{"ask" => id, "blocking" => blocking}
    )
  end

  # an approval-class card (publish, upload, data_delete) goes to the topic manager when the topic's approval
  # mode lets it decide that class
  defp route_to_manager(%{"irreversible_class" => cls} = ask, ctx) when cls in @agent_irreversible do
    if Polianka.ApprovalMode.manager_decides?(Polianka.ApprovalMode.for_topic(ctx.topic), cls),
      do: Map.put(ask, "route", "manager"),
      else: ask
  end

  defp route_to_manager(ask, _ctx), do: ask

  def max_open_asks, do: 6

  def max_questions, do: 8

  def ask_errors(a, ctx) do
    irr = a["irreversible_class"]
    mine = Db.where(ctx.proj, "asks", &(&1["session"] == ctx.session and &1["status"] == "open"))
    open = length(mine)

    (class_errors(open, irr, a) ++ question_errors(a["questions"], irr) ++ access_ask_errors(a, irr))
    |> Enum.filter(&is_binary/1)
    |> Kernel.++(ask_shape_errors(a))
    |> Kernel.++(supersede_errors(a, ctx))
    |> Kernel.++(duplicate_errors(a, mine))
  end

  # one open card per question: the same takeaway, or a question set sharing a question, is the same card
  defp duplicate_errors(a, mine) do
    keys = MapSet.new(question_keys(a))

    case Enum.find(mine, &(&1["id"] != a["supersedes"] and not MapSet.disjoint?(keys, MapSet.new(question_keys(&1))))) do
      %{"id" => id} ->
        [
          "duplicate: ask #{id} is already open with this question; to change it, send it again with supersedes: \"#{id}\""
        ]

      _ ->
        []
    end
  end

  @doc "The normalized texts that make two asks the same question: the takeaway and each question of a set."
  def question_keys(a) do
    qs = for q <- as_list(a["questions"]), is_map(q), is_binary(q["question"]), do: q["question"]

    [a["takeaway"] | qs]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&norm_question/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp as_list(l) when is_list(l), do: l

  defp as_list(s) when is_binary(s) do
    case JSON.decode(s) do
      {:ok, l} when is_list(l) -> l
      _ -> []
    end
  end

  defp as_list(_), do: []

  defp norm_question(s) do
    s
    |> String.downcase()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.replace(~r/[?.!:\s]+$/u, "")
  end

  # supersedes cancels the old ask: only whoever could cancel it may name it
  defp supersede_errors(%{"supersedes" => id}, ctx) when is_binary(id) do
    if open_ask?(ctx, id) and not may_cancel_ask?(ctx, Lookup.get(ctx, "asks", id)),
      do: ["supersedes: not your ask #{id} (only its session, an ancestor, or Lili)"],
      else: []
  end

  defp supersede_errors(_, _), do: []

  defp class_errors(open, irr, a) do
    [
      open >= max_open_asks() && "too_many_open_asks: resolve or cancel some (hub_ask_cancel)",
      (is_binary(irr) and Map.has_key?(@reserved_irreversible, irr)) &&
        "irreversible_class: #{irr} asks are created by #{@reserved_irreversible[irr]}",
      (is_binary(irr) and not Map.has_key?(@reserved_irreversible, irr) and irr not in @agent_irreversible) &&
        "irreversible_class: unknown class #{irr}",
      (a["action"] != nil and irr not in @agent_irreversible) && "action: only for data_delete, publish or upload"
    ]
  end

  defp question_errors(qs, irr) do
    [
      (qs != nil and not is_list(qs)) && "questions: an array of {id, question, options[], recommended?}",
      bad_question_count?(qs) && "questions: give 1-#{max_questions()} questions",
      (qs != nil and is_binary(irr)) && "questions: an irreversible_class ask is a single question"
    ]
  end

  defp bad_question_count?(qs), do: is_list(qs) and (qs == [] or length(qs) > max_questions())

  # An answer to a question card grants nothing: Lili answers "grant read-only" and the sandbox is unchanged. Sandbox
  # access has one door, hub_access_request, so a question that asks for it is refused with that pointer.
  @access_verb ~r/\b(grant|give|need|needs|request|requesting|allow|enable|unlock|widen)\b[^.\n]{0,50}\b(read-only|read|write|network|commit|jobs?)\b[^.\n]{0,30}\b(access|permission|rights)\b/i
  @access_empty ~r/\b(empty|unreadable|not readable)\b[^.\n]{0,30}\b(in my|in the) sandbox\b|\bsandbox\b[^.\n]{0,30}\b(is|looks|was) (empty|unreadable)\b|\bblocked on (read|write|network)[- ]?(only )?access\b/i
  @access_ask_error "this asks for sandbox access, and answering a question card grants nothing: use hub_access_request " <>
                      "(write, network, commit, jobs; reading the whole filesystem needs no request). If this is a real " <>
                      "decision, not an access request, reword it without grant / read / write / access wording"
  @access_option ~r/^(grant|allow)(_|$)|(_|^)(ro|rw)$|^repo_(read|write)\b/i

  @doc false
  def access_ask_errors(_a, irr) when is_binary(irr), do: []

  def access_ask_errors(a, _irr) do
    if access_ask?(a), do: [@access_ask_error], else: []
  end

  defp access_ask?(a) do
    qs = if is_list(a["questions"]), do: Enum.filter(a["questions"], &is_map/1), else: []
    parts = [a | qs]

    Enum.any?(ask_texts(parts), &(Regex.match?(@access_verb, &1) or Regex.match?(@access_empty, &1))) or
      Enum.any?(option_ids(parts), &Regex.match?(@access_option, &1))
  end

  # every sentence an asker wrote: takeaway, body, question and each option's label and consequence
  defp ask_texts(parts) do
    texts = for m <- parts, k <- ~w(takeaway body question), is_binary(m[k]), do: m[k]
    texts ++ for m <- parts, o <- opt_list(m), x <- opt_texts(o), do: x
  end

  defp option_ids(parts), do: for(m <- parts, o <- opt_list(m), is_map(o), is_binary(o["id"]), do: o["id"])

  defp opt_list(m), do: if(is_list(m["options"]), do: m["options"], else: [])
  defp opt_texts(o) when is_binary(o), do: [o]
  defp opt_texts(o) when is_map(o), do: for(k <- ~w(label consequence), is_binary(o[k]), do: o[k])
  defp opt_texts(_), do: []

  # TS asks.ts validateAsk/normalizeQuestions: every failed rule at once, so the agent fixes it in one go
  defp ask_shape_errors(a) do
    qs = a["questions"]
    kind = if a["kind"] == "review", do: "review", else: "question"
    opts = ask_options(a["options"])

    opts =
      if kind == "review" and opts == [], do: [%{"id" => "approve"}, %{"id" => "edit"}, %{"id" => "reject"}], else: opts

    top = if qs != nil, do: question_top_errors(a, kind), else: option_errors(a, kind, opts)

    ask_text_errors(a)
    |> Kernel.++(top)
    |> Kernel.++(if is_list(qs), do: question_errors(qs), else: [])
    |> Enum.filter(&is_binary/1)
  end

  defp ask_text_errors(a) do
    tk = if is_binary(a["takeaway"]), do: String.trim(a["takeaway"]), else: ""
    blocking = Map.get(a, "blocking", is_binary(a["irreversible_class"]))
    mw = if is_binary(a["meanwhile"]), do: String.trim(a["meanwhile"]), else: ""

    [
      (tk == "" or String.length(tk) > 120 or String.contains?(tk, "\n")) &&
        "takeaway: state the decision in one line of at most 120 chars, e.g. \"Drop pair-r24m labels from training?\"",
      (is_binary(a["body"]) and String.length(a["body"]) > 4000) && "body: at most 4000 chars",
      (is_list(a["evidence"]) and length(a["evidence"]) > 6) && "evidence: at most 6 attachments",
      (blocking not in [false, nil] and mw == "") &&
        "meanwhile: say what you'll do while waiting (or \"nothing else: blocked on this\")",
      String.length(mw) > 300 && "meanwhile: at most 300 chars"
    ]
  end

  defp question_top_errors(a, kind) do
    [
      kind == "review" && "questions: not for review asks",
      (is_list(a["options"]) and a["options"] != []) &&
        "options: put the options inside questions[], not beside them"
    ]
  end

  defp option_errors(a, kind, opts) do
    irr = a["irreversible_class"]
    allow = Map.get(a, "allow_free_text", true) not in [false, nil]
    max_opts = if is_binary(irr), do: 8, else: 5
    rec = a["recommended"]

    [
      (opts == [] and not allow) && "options: give 2-5 options, each with its consequence (or allow_free_text)",
      length(opts) > max_opts && "options: give 2-#{max_opts} options, each with its consequence",
      not uniq?(opts) && "options: option ids must be unique",
      (kind == "question" and rec != nil and not Enum.any?(opts, &(&1["id"] == to_string(rec)))) &&
        "recommended: pick one option id; you'll proceed with it if Lili is away",
      # R13: every ask carries a recommendation (it goes ahead with it after 10 min unless irreversible)
      (kind == "question" and opts != [] and rec in [nil, ""]) &&
        "recommended: required; pick the option you'd take (after 10 min without an answer you go ahead with it, unless irreversible)"
    ]
  end

  defp question_errors(qs) do
    errs =
      qs
      |> Enum.with_index()
      |> Enum.flat_map(fn {q, i} ->
        q = if is_map(q), do: q, else: %{}
        at = "questions[#{i}]"
        text = if is_binary(q["question"]), do: String.trim(q["question"]), else: ""
        opts = ask_options(q["options"])
        allow = Map.get(q, "allow_free_text", true) not in [false, nil]

        recs =
          case q["recommended"] do
            nil -> []
            l when is_list(l) -> Enum.map(l, &to_string/1)
            r -> [to_string(r)]
          end

        why = if q["why"] != nil, do: String.trim(to_string(q["why"])), else: ""

        [
          (text == "" or String.length(text) > 300) && "#{at}.question: the question in at most 300 chars",
          (opts == [] and not allow) && "#{at}.options: give 2-5 options (or allow_free_text)",
          length(opts) > 5 && "#{at}.options: give 2-5 options, each with its consequence",
          not uniq?(opts) && "#{at}.options: option ids must be unique",
          Enum.any?(recs, fn r -> not Enum.any?(opts, &(&1["id"] == r)) end) &&
            "#{at}.recommended: pick option id(s) of this question",
          (opts != [] and recs == []) && "#{at}.recommended: required; pick the option you'd take",
          (length(recs) > 1 and !q["multi"]) && "#{at}.recommended: several only for multi questions",
          String.length(why) > 300 && "#{at}.why: at most 300 chars"
        ]
      end)

    ids = qs |> Enum.with_index(1) |> Enum.map(fn {q, i} -> String.trim(to_string((is_map(q) && q["id"]) || i)) end)
    errs ++ [length(Enum.uniq(ids)) != length(ids) && "questions: question ids must be unique"]
  end

  defp ask_options(raw) when is_list(raw) do
    raw
    |> Enum.with_index(1)
    |> Enum.map(fn
      {o, i} when is_binary(o) ->
        %{"id" => if(String.length(o) <= 24 and not String.match?(o, ~r/\s/), do: o, else: to_string(i))}

      {o, i} when is_map(o) ->
        %{"id" => to_string(o["id"] || i)}

      {_, i} ->
        %{"id" => to_string(i)}
    end)
  end

  defp ask_options(_), do: []

  defp uniq?(opts), do: length(Enum.uniq_by(opts, & &1["id"])) == length(opts)

  # F47: the ask's own session, one of its ancestors in the same topic, or Lili
  defp cancel_ask(a, ctx) do
    cond do
      not open_ask?(ctx, a["id"]) ->
        {:error, "hub_ask_cancel: no open ask #{a["id"]}"}

      not may_cancel_ask?(ctx, Lookup.get(ctx, "asks", a["id"])) ->
        {:error, "hub_ask_cancel: not your ask #{a["id"]} (only its session, an ancestor, or Lili)"}

      true ->
        ok(
          [ev(ctx, 0, "ask.cancelled", %{"ask" => a["id"], "reason" => a["reason"] || "cancelled by its author"})],
          "Ask #{a["id"]} cancelled.",
          %{"ok" => true}
        )
    end
  end

  # an obsolete assumption (resolved in text, overtaken by a new design): its session or an ancestor
  # withdraws it; the ledger entry is reverted by the agent (not a human confirm), so it leaves the
  # chat, Needs you and the feed, and the note keeps "withdrawn: <reason>" as the trace
  defp withdraw_assumption(l, a, ctx) do
    reason = a["reason"] |> to_string() |> String.trim()
    owner = l["by_node"]

    cond do
      l["topic"] not in [nil, ctx.topic] ->
        {:error, "hub_ask_cancel: #{l["id"]} is not in this topic"}

      l["status"] != "active" ->
        {:error, "hub_ask_cancel: assumption #{l["id"]} is already #{l["status"]}"}

      reason == "" ->
        {:error, "hub_ask_cancel: give a one-line reason why assumption #{l["id"]} is obsolete"}

      not may_withdraw?(ctx, owner) ->
        {:error, "hub_ask_cancel: not your assumption #{l["id"]} (only its session, an ancestor, or Lili)"}

      true ->
        withdrawn(l, ctx, reason)
    end
  end

  defp may_withdraw?(ctx, owner) do
    ctx[:actor] == "human" or owner == ctx.session or (owner == nil and root?(ctx)) or descendant?(ctx, owner)
  end

  defp withdrawn(l, ctx, reason) do
    s = %{
      "target" => l["id"],
      "op" => "revert",
      "by" => by(ctx),
      "note" => "withdrawn: #{trunc(reason, 200)}",
      "ts" => ctx.ts
    }

    ok(
      [
        ev(
          ctx,
          0,
          "ledger.appended",
          %{"kind" => "status", "status" => s},
          "assumption withdrawn: #{trunc(reason, 120)}"
        )
      ],
      "Assumption #{l["id"]} withdrawn: #{trunc(reason, 120)}",
      %{"ok" => true, "withdrawn" => l["id"]}
    )
  end

  defp may_cancel_ask?(ctx, ask) do
    owner = ask["session"] || ask["node"]

    cond do
      ctx[:actor] == "human" -> true
      ask["topic"] not in [nil, ctx.topic] -> false
      owner == nil -> root?(ctx)
      owner == ctx.session -> true
      true -> descendant?(ctx, owner)
    end
  end
end
