defmodule Polianka.Root.PromptRules do
  @moduledoc """
  Prompt rule fragments (spec c12, lane K).

  A fragment is a shipped prompt file `records/<name>/new`, used in a prompt file as `{{rule_<name>}}`. Its front
  matter names the rule and summarises it:

      ---
      id: records/<name>/new
      version: 1
      rule: K4
      summary: access you are granted applies at your next tool call
      ---

  The records migration is done (every kind is "new"), so every fragment always renders its text.
  """

  alias Polianka.Root.PromptFile

  @re ~r{^records/([a-z][a-z0-9_]*)/new$}

  @doc "Fragments in `lib`: `%{name => PromptFile}`."
  def fragments(lib) do
    for {id, f} <- lib.shipped, [_, name] <- [Regex.run(@re, id)], into: %{}, do: {name, f}
  end

  @doc "True for a prompt id that is a fragment (not a role or settings layer)."
  def fragment_id?(id), do: Regex.match?(@re, id)

  @doc "Rule id (`K1`...) of a fragment."
  def rule(%PromptFile{meta: m}), do: m["rule"]

  @doc "Template variables `%{\"rule_<name>\" => text}`, each fragment rendered with `vars` (the other variables)."
  def vars(lib, vars) do
    for {name, f} <- fragments(lib), into: %{} do
      {"rule_" <> name, String.trim_trailing(PromptFile.render!(f.body, vars, f.id))}
    end
  end
end
