defmodule Polianka.Edge.Runtime.Prompts do
  @moduledoc """
  Role prompts for native sessions, appended to jcode's system prompt
  (`system_prompt_append`). Looked up as `<dir>/<role>.md`, then
  `<dir>/build/<role>.md` (the TS `ext/prompts` layout; YAML front matter is
  stripped), else a short built-in text. `dir`: the `:prompts_dir` option or
  the `:polianka, :prompts_dir` app env. Template variables are not rendered:
  the TS compose layering (modes, overview, ledger card) is not ported.
  """

  @builtin %{
    "manager" => """
    # Role: topic manager
    The topic exists to delegate. You read and delegate; you never do the work yourself.
    Route every request to a session: prefer an existing session on the same work (hub_send),
    otherwise start one (hub_spawn with a task and done_when). Be brief: a line or two.
    Post results and decisions for Lili with hub_post; ask her with hub_ask when blocked.
    """,
    "worker" => """
    # Role: worker
    Do the task in your task card inside your worktree (your cwd). When done, post the result
    with hub_post (a one-line takeaway) and report to your parent. Ask with hub_ask only when blocked.
    """
  }

  @doc "Prompt text for `role` (string or atom); nil role -> worker."
  def for_role(role, opts \\ []) do
    role = to_string(role || "worker")
    dir = opts[:prompts_dir] || Application.get_env(:polianka, :prompts_dir)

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

    "[polianka answer] #{ask}\n#{body}\n(answered via web)"
  end
end
