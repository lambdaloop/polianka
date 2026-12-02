defmodule Polianka.Lint.AccessChangeCallersTest do
  # An access change reaches a session row through one path: the edge command "set_access" ends in
  # `Sessions.set_access/6`, which is the only caller of `Access.Apply.change/3`. Grants that come from an answered card
  # also pass `AccessIntents` (recorded, delivered, then settled applied or failed). A new caller of either function
  # would change a session's access with no intent state, no audit row and no timeline entry, so it fails here.
  use ExUnit.Case, async: true

  @apply_callers ["lib/polianka/edge/runtime/sessions.ex"]
  @set_access_callers [
    "lib/polianka/edge/runtime/sessions.ex",
    "lib/polianka/edge/commands/access.ex",
    "lib/polianka/edge/runtime/settings_change.ex"
  ]

  defp sources, do: Path.wildcard("lib/**/*.ex")

  defp offenders(regex_for, allowed) do
    for f <- sources(), f not in allowed, src = File.read!(f), Regex.match?(regex_for.(src), src), do: f
  end

  # the names `Polianka.Access.Apply` is called by in a file: the full name and each alias of it
  defp apply_names(src) do
    aliased =
      Regex.scan(~r/alias\s+Polianka\.Access\.Apply(?:,\s*as:\s*(\w+))?/, src)
      |> Enum.map(fn
        [_, as] -> as
        [_] -> "Apply"
      end)

    Enum.uniq(["Polianka.Access.Apply" | aliased])
  end

  test "Access.Apply.change/3 is called only by Sessions.set_access/6" do
    bad =
      offenders(
        fn src ->
          Regex.compile!("\\b(" <> Enum.map_join(apply_names(src), "|", &Regex.escape/1) <> ")\\.change\\(")
        end,
        @apply_callers
      )

    assert bad == [],
           "#{inspect(bad)} call Access.Apply.change/3 directly. Change access with the edge command " <>
             "\"set_access\" (it goes through Sessions.set_access/6) and, for an answered card, through " <>
             "Polianka.Edge.Runtime.AccessIntents, so the change has an intent state, an audit row and a timeline entry."
  end

  test "Sessions.set_access/6 is called only by the set_access command family" do
    bad = offenders(fn _ -> ~r/\bSessions\.set_access\(/ end, @set_access_callers)

    assert bad == [],
           "#{inspect(bad)} call Sessions.set_access/6 directly. Run the edge command \"set_access\" instead " <>
             "(Polianka.Edge.Commands.run/3), and let an answered card go through AccessIntents."
  end

  test "the allowed callers still exist, so the check is not vacuous" do
    assert File.read!("lib/polianka/edge/runtime/sessions.ex") =~ ~r/AccessApply\.change\(/
    assert File.read!("lib/polianka/edge/commands/access.ex") =~ ~r/Sessions\.set_access\(/
  end
end
