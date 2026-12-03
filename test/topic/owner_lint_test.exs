defmodule Polianka.Topic.OwnerLintTest do
  # architecture S2: every path that starts a session or writes to a topic asks `Owner.local?/1` first. This scans the
  # source of each entry function; a new entry point is added to @entries, and the mutation check proves the scan bites.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # {file, a line that opens the function, label}
  @entries [
    {"lib/polianka/edge/runtime/sessions.ex", "def start_resume(", "Sessions.start_resume"},
    {"lib/polianka/session/supervisor.ex", "def start(", "Session.Supervisor.start"},
    {"lib/polianka/edge/runtime/lease.ex", "def attach(", "Lease.attach"},
    {"lib/polianka/edge/commands.ex", "def run(", "Commands.run"},
    {"lib/polianka/edge/commands/lifecycle.ex", "defp do_topic_attach(", "do_topic_attach"}
  ]

  def guarded?(source, opener) do
    lines = String.split(source, "\n")

    case Enum.find_index(lines, &String.contains?(&1, opener)) do
      nil -> false
      i -> lines |> Enum.drop(i) |> Enum.take(25) |> Enum.any?(&String.contains?(&1, "Owner.local?"))
    end
  end

  for {file, opener, label} <- @entries do
    test "#{label} asks Owner.local?" do
      text = File.read!(Path.join(@root, unquote(file)))

      assert guarded?(text, unquote(opener)),
             "#{unquote(label)} (#{unquote(file)}) must ask Polianka.Topic.Owner.local?/1 before it starts or writes"
    end
  end

  test "the scan fails on a source without the guard (mutation check)" do
    text = File.read!(Path.join(@root, "lib/polianka/edge/runtime/lease.ex"))
    assert guarded?(text, "def attach(")
    stripped = String.replace(text, "Owner.local?", "Owner.removed")
    refute guarded?(stripped, "def attach(")
    refute guarded?(text, "def no_such_function(")
  end
end
