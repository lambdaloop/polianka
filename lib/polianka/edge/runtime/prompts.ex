defmodule Polianka.Edge.Runtime.Prompts do
  @moduledoc """
  Role prompts for native sessions, appended to jcode's system prompt
  (`system_prompt_append`). Looked up as `<dir>/<role>.md`, then
  `<dir>/build/<role>.md` (the TS `ext/prompts` layout; YAML front matter is
  stripped), else a short built-in text. `dir`: the `:prompts_dir` option or
  the `:polianka, :prompts_dir` app env. `for_role/2` does not render
  template variables; `compose/3` is the full TS compose layering
  (modes, folder overrides, ledger card, presence) from `Polianka.Root`.
  """

  alias Polianka.Root.PromptRules

  @builtin %{
    "manager" => """
    # Role: topic manager
    The topic exists to delegate. You read and delegate; you never do the work yourself.
    Route every request to a session: prefer an existing session on the same work (hub_send),
    otherwise start one (hub_spawn with a task and done_when). Be brief: a line or two.
    Write findings for Lili with hub_claim (figure or table) and short notes with hub_note; ask her with hub_ask when blocked.
    """,
    "worker" => """
    # Role: worker
    Do the task in your task card inside your worktree (your cwd). When done, post the result
    with hub_note (one line) and report to your parent. Ask with hub_ask only when blocked.
    """
  }

  @doc "Prompt text for `role` (string or atom); nil role -> worker."
  def for_role(role, opts \\ []) do
    role = to_string(role || "worker")
    dir = opts[:prompts_dir] || Polianka.Config.get(:prompts_dir)

    from_dir =
      dir &&
        Enum.find_value([Path.join(dir, role <> ".md"), Path.join([dir, "build", role <> ".md"])], fn p ->
          case File.read(p) do
            {:ok, s} -> strip_front_matter(s)
            _ -> nil
          end
        end)

    from_dir || Map.get(@builtin, role, @builtin["worker"])
  end

  @doc """
  Full TS-equivalent prompt for a session via the ported compose layering
  (`Polianka.Root.PromptsRt.compose_for/4`): base, mode, role layers, folder
  overrides, overview, ledger card (+actions), task, presence. `st` is the root
  state view (see `test/root/fixtures/input_compose.json`). Returns
  `{:ok, text, composed}` (sections joined by a blank line, as the TS
  prompt_sections are delivered in order) or `{:error, %PromptError{}}`.
  Shipped prompts: `:prompts_dir` option or app env; folder overrides from
  `st["repo"]` when `st["folder"] != false`.
  """
  def compose(st, sid, opts \\ []) do
    alias Polianka.Root.{PromptCompose, PromptsRt}

    dir =
      opts[:prompts_dir] || Polianka.Config.get(:prompts_dir) ||
        raise(Polianka.Root.PromptError.new("no_prompts_dir", "no :prompts_dir configured"))

    repo = if st["folder"] != false, do: opts[:repo] || st["repo"]
    lib = opts[:library] || PromptCompose.cached_library(shipped_dir: dir, repo: repo)
    c = PromptsRt.compose_for(st, lib, sid, Keyword.take(rule_opts(opts, st, lib), [:read_task, :over, :record_modes]))

    {:ok,
     c.sections
     |> Enum.reject(&(elem(&1, 1) in [nil, ""]))
     |> Enum.map_join("\n\n", fn {k, v} -> "<#{k}>\n#{v}\n</#{k}>" end), c}
  rescue
    e in Polianka.Root.PromptError -> {:error, e}
  end

  # c12: `:record_modes` as given, else read from a `:records_store` for the topic (Switch.mode, rollback honoured)
  defp rule_opts(opts, st, lib) do
    case {opts[:record_modes], opts[:records_store], get_in(st, ["topic", "name"])} do
      {nil, store, topic} when store != nil and is_binary(topic) ->
        Keyword.put(opts, :record_modes, PromptRules.modes(store, topic, PromptRules.kinds(lib)))

      _ ->
        opts
    end
  end

  @doc """
  Rendered text of the prompt blocks `ids` for session `sid` (a setting that changed mid-session),
  from the same library `compose/3` reads. Raises like `compose/3` when no prompts dir is set.
  """
  def blocks_text(st, sid, ids, opts \\ []) do
    alias Polianka.Root.{PromptCompose, PromptsRt}

    dir = opts[:prompts_dir] || Polianka.Config.get(:prompts_dir)
    repo = if st["folder"] != false, do: opts[:repo] || st["repo"]
    lib = opts[:library] || PromptCompose.cached_library(shipped_dir: dir, repo: repo)
    PromptsRt.blocks_for(st, lib, sid, ids)
  end

  @doc false
  def strip_front_matter("---\n" <> rest) do
    case String.split(rest, "\n---\n", parts: 2) do
      [_, body] -> String.trim(body)
      _ -> String.trim(rest)
    end
  end

  def strip_front_matter(s), do: String.trim(s)

  @doc """
  The task card sent as a session's first message (TS children.ts taskCard):
  task, context, done_when, from a spawn map.
  """
  def task_card(name, spawn) when is_map(spawn) do
    parts =
      [
        {"Task", spawn["task"]},
        {"Context", spawn["context"]},
        {"Done when", spawn["done_when"]},
        {"Access", spawn["access"]}
      ]
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)
      |> Enum.map(fn {h, v} -> "## #{h}\n#{if is_binary(v), do: v, else: JSON.encode!(v)}" end)

    Enum.join(["[polianka task] #{name}" | parts], "\n\n")
  end

  def task_card(name, _), do: "[polianka task] #{name}"

  @doc """
  The session's task.md (TS children.ts task card): Task, Context, Done when, Access, the
  reviewer's do_not_trust, "When finished", the session's real worktree, a ledger slice.
  opts: :scratch (rel dir), :cwd, :branch, :role, :ledger (text).
  """
  def task_md(name, spawn, opts \\ []) do
    spawn = if is_map(spawn), do: spawn, else: %{}
    scratch = opts[:scratch] || "dev/sessions/#{name}"
    str = &card_str/1
    done = card_done_when(spawn["done_when"], str)
    dnt = card_do_not_trust(spawn, opts[:role], str)
    wt = card_worktree(opts)

    ledger = if opts[:ledger] not in [nil, ""], do: "## Relevant ledger entries\n" <> opts[:ledger]

    [
      "# Task card — #{name}",
      spawn["task"] not in [nil, ""] && "## Task\n" <> str.(spawn["task"]),
      spawn["context"] not in [nil, ""] && "## Context\n" <> str.(spawn["context"]),
      done,
      spawn["access"] not in [nil, ""] && "## Access\n" <> str.(spawn["access"]),
      dnt,
      "## When finished\nMake sure your report has its result line (report_update), then call contact_parent with reason \"done\" and stop. report.json is derived from your report; write #{scratch}/report.json yourself only if your role asks for fields the report lacks.#{if done != nil, do: "\nBefore that, close each Done when item you met: report_update set on id now with done_when items {text, need, state: done, evidence} (a claim id, commit sha or job id), or state dropped with a note. The page ticks only items you close."}",
      wt,
      ledger
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n\n")
    |> Kernel.<>("\n")
  end

  defp card_str(v) when is_binary(v), do: v
  defp card_str(v), do: JSON.encode!(v)

  defp card_done_when(l, str) when is_list(l) and l != [],
    do: ["## Done when" | Enum.map(l, &"- #{str.(&1)}")] |> Enum.join("\n")

  defp card_done_when(v, _str) when v in [nil, "", []], do: nil
  defp card_done_when(v, str), do: "## Done when\n" <> str.(v)

  defp card_do_not_trust(spawn, "reviewer", str) do
    "## do_not_trust\n" <>
      ((spawn["do_not_trust"] && str.(spawn["do_not_trust"])) ||
         "The reviewed work's own report, captions and claims: check the artifacts yourself.")
  end

  defp card_do_not_trust(_spawn, _role, _str), do: nil

  defp card_worktree(opts) do
    cond do
      is_binary(opts[:branch]) and is_binary(opts[:cwd]) ->
        "## Your worktree\nYou already run in your own git worktree `#{opts[:cwd]}` on branch `#{opts[:branch]}`, a tree of the repo `#{opts[:repo] || "?"}`: edit, test and commit there (do not create another worktree)."

      is_binary(opts[:repo]) and is_binary(opts[:cwd]) ->
        "## Checkout\nNo checkout: this session has no worktree and edits nothing in the repo. Its folder is `#{opts[:cwd]}` (write your files there); the repo `#{opts[:repo]}` is read only."

      true ->
        nil
    end
  end

  @doc """
  The answer message (TS asks.ts deliverAnswer): `[polianka answer] <ask> ...`.
  `args`: `option` | `text` | `answers`.
  """
  def answer_text(args) do
    ask = args["ask"] || "?"

    body =
      cond do
        is_binary(args["option"]) -> "Lili chose #{args["option"]}"
        is_binary(args["text"]) -> ~s(Lili answered: "#{args["text"]}")
        is_map(args["answers"]) or is_list(args["answers"]) -> "Lili answered: " <> JSON.encode!(args["answers"])
        true -> "Lili answered."
      end

    # a spec/fix gate's deliver text (set by the topic server, TS moduleAnswer)
    extra = if is_binary(args["extra"]) and args["extra"] != "", do: "\n" <> args["extra"], else: ""
    "[polianka answer] #{ask}\n#{body}\n(answered via web)" <> extra
  end

  @doc "Lili's delegate request for the topic manager (TS root.ts delegateText)."
  def delegate_text(%{task: task} = r) do
    quoted = task |> String.split("\n") |> Enum.map_join("\n", &("> " <> &1))

    s = Polianka.Settings.normalize(r[:settings] || Polianka.Settings.preset(r.mode) || %{})

    req =
      "Requested: #{Polianka.Settings.summary(s)} · name #{r[:name] || "(pick one)"} · model #{r[:model] || "default"} · thinking #{r[:thinking] || "default"}."

    args =
      ~s(access:#{JSON.encode!(s["access"])}, pace:"#{s["pace"]}", plan:"#{s["plan"]}") <>
        if(r[:name], do: ~s(, name:"#{r.name}"), else: "") <>
        if(r[:model], do: ~s(, model:"#{r.model}"), else: "") <>
        if(r[:thinking], do: ~s(, thinking:"#{r.thinking}"), else: "")

    Enum.join(
      [
        "[polianka delegate] Lili asks you to delegate this task (from the #{r[:via] || "web"}):",
        "",
        quoted,
        "",
        req,
        "Do this now: write a good task card (goal, context/links, done criteria, budget, write paths if known, first step) and call hub_spawn with #{args} and that card as the task (pick a readable slug name if none was given).",
        "If it duplicates a live session, send it there with hub_send instead and say so. Don't do the work yourself.",
        "Then reply in one or two lines with hub_note: the session name, its settings and model, and its first step."
      ],
      "\n"
    )
  end
end
