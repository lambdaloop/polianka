defmodule Polianka.Root.PromptRules do
  @moduledoc """
  Prompt rules that follow the records migration switch (spec c12, lane K).

  c12: a prompt line ships only when the code under it is live. The records migration switches per kind and per
  topic (`Polianka.Records.Switch`), so a rule's text is picked per session from the switch modes of its topic,
  not per release.

  A fragment is a pair of shipped prompt files `records/<name>/old` and `records/<name>/new`. A prompt file uses it
  as `{{rule_<name>}}`. The `new` file's front matter says when it applies and what to tell a running session:

      ---
      id: records/<name>/new
      version: 1
      rule: K4
      needs: {grant: new}
      summary: access you are granted applies at your next tool call
      ---

  The new text is used when every kind in `needs` is `"new"` for the topic; `"old"`, `"shadow"`, a missing kind
  and the rollback flag (`Switch.rollback?/0`) all give the old text, which is today's wording byte for byte.
  """

  alias Polianka.Records.Switch
  alias Polianka.Root.PromptFile

  @re ~r{^records/([a-z][a-z0-9_]*)/(old|new)$}

  @type modes :: %{optional(String.t()) => String.t()}

  @doc "Fragments in `lib`: `%{name => %{old: PromptFile | nil, new: PromptFile | nil}}`."
  def fragments(lib) do
    for {id, f} <- lib.shipped, [_, name, half] <- [Regex.run(@re, id)], reduce: %{} do
      acc ->
        h = String.to_existing_atom(half)
        Map.update(acc, name, %{old: nil, new: nil} |> Map.put(h, f), &Map.put(&1, h, f))
    end
  end

  @doc "True for a prompt id that is a fragment (not a role or settings layer)."
  def fragment_id?(id), do: Regex.match?(@re, id)

  @doc "Kinds the new text of a fragment needs (sorted); `[]` means the new text never applies."
  def needs(%{new: %PromptFile{meta: %{"needs" => n}}}) when is_map(n), do: n |> Map.keys() |> Enum.sort()
  def needs(_), do: []

  @doc "Every kind some fragment of `lib` needs."
  def kinds(lib), do: lib |> fragments() |> Map.values() |> Enum.flat_map(&needs/1) |> Enum.uniq() |> Enum.sort()

  @doc "Rule id (`K1`...) of a fragment, from its new file."
  def rule(%{new: %PromptFile{meta: m}}), do: m["rule"]
  def rule(_), do: nil

  @doc ~s|`"new"` when all needed kinds are `"new"` in `modes` and rollback is off, else `"old"`.|
  @spec pick(map(), modes() | nil) :: String.t()
  def pick(frag, modes), do: if(frag.new != nil and new?(modes, needs(frag)), do: "new", else: "old")

  @doc ~s(True when `kinds` is non-empty, every one is `"new"` in `modes` and rollback is off.)
  @spec new?(modes() | nil, [String.t()]) :: boolean()
  def new?(modes, kinds),
    do: kinds != [] and not Switch.rollback?() and Enum.all?(kinds, &(Map.get(modes || %{}, &1) == "new"))

  @doc ~s(Which text each fragment uses for `modes`: `%{name => "old" | "new"}`.)
  def used(lib, modes), do: Map.new(fragments(lib), fn {n, f} -> {n, pick(f, modes)} end)

  @doc """
  Template variables `%{"rule_<name>" => text}` for `modes`, each fragment rendered with `vars` (the other template
  variables). A fragment whose picked file is missing gets no variable, so a prompt using it fails `missing_var`.
  """
  def vars(lib, modes, vars) do
    for {name, frag} <- fragments(lib), f = Map.get(frag, String.to_existing_atom(pick(frag, modes))), into: %{} do
      {"rule_" <> name, String.trim_trailing(PromptFile.render!(f.body, vars, f.id))}
    end
  end

  @doc """
  Switch modes of `topic` for the kinds the fragments need, read from a records store (`Switch.mode/3`, so the
  rollback flag gives `"old"`). `kinds` is usually `kinds(lib)`. A store that cannot be read gives `"old"`, so a
  prompt never fails or turns new because of the store.
  """
  def modes(store, topic, kinds) when is_list(kinds), do: Map.new(kinds, &{&1, safe_mode(store, &1, topic)})

  defp safe_mode(store, kind, topic) do
    Switch.mode(store, kind, topic)
  catch
    k, r -> Polianka.Safe.fallback(:prompt_rules_safe_mode, k, r, "old")
  end

  @doc """
  Lines telling a running session which rules changed since its prompt was composed (`used` is the
  `record_modes` map of its prompt record). D2's wake digest adds them, one line per changed rule:
  `"rule changed: <summary>"` from the front matter of the text now in force.
  """
  def changed_lines(lib, used, modes) when is_map(used) do
    frags = fragments(lib)

    for {name, now} <- Enum.sort(used(lib, modes)), Map.get(used, name, "old") != now, uniq: true do
      f = Map.get(frags[name], String.to_existing_atom(now))
      "rule changed: " <> ((f && f.meta["summary"]) || String.trim(f.body))
    end
  end

  @doc "True when a prompt composed with `used` would read differently under `modes`."
  def stale?(lib, used, modes), do: changed_lines(lib, used, modes) != []
end
