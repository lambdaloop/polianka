defmodule Polianka.Topic.OwnerLintTest do
  # architecture S2: every path that starts a session or writes to a topic asks `Owner.local?/1` first. This scans the
  # source of each entry function; a new entry point is added to @entries, and the mutation check proves the scan bites.
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)

  # {file, a line that opens the function, label, what it must mention (default Owner.local?)}
  @entries [
    {"lib/polianka/edge/runtime/sessions.ex", "def start_resume(", "Sessions.start_resume"},
    {"lib/polianka/session/supervisor.ex", "def start(", "Session.Supervisor.start"},
    {"lib/polianka/edge/runtime/lease.ex", "def attach(", "Lease.attach"},
    {"lib/polianka/edge/commands.ex", "def run(", "Commands.run"},
    {"lib/polianka/edge/commands/lifecycle.ex", "defp do_topic_attach(", "do_topic_attach"},
    {"lib/polianka/topic/writer.ex", "def write(", "Topic.Writer.write", "Owner.writable?"},
    {"lib/polianka/topic/writer.ex", "def write_nowait(", "Topic.Writer.write_nowait", "Owner.writable?"},
    {"lib/polianka/topic/warmer.ex", "defp warm_all(", "Topic.Warmer.warm_all"},
    {"lib/polianka/session/server/connect.ex", "defp ensure_opts(", "daemon launch (Connect.ensure_opts)",
     "Owner.start_allowed?"},
    {"lib/polianka/topic_link/owner.ex", "defp live_route(", "TopicLink.Owner.live_route", "TopicOwner.window"}
  ]

  def guarded?(source, opener, needle \\ "Owner.local?") do
    lines = String.split(source, "\n")

    case Enum.find_index(lines, &String.contains?(&1, opener)) do
      nil -> false
      i -> lines |> Enum.drop(i) |> Enum.take(25) |> Enum.any?(&String.contains?(&1, needle))
    end
  end

  for {file, opener, label, needle} <-
        Enum.map(@entries, fn
          {f, o, l} -> {f, o, l, "Owner.local?"}
          full -> full
        end) do
    test "#{label} asks #{needle}" do
      text = File.read!(Path.join(@root, unquote(file)))

      assert guarded?(text, unquote(opener), unquote(needle)),
             "#{unquote(label)} (#{unquote(file)}) must ask Polianka.Topic.Owner (#{unquote(needle)}) before it starts or writes"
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
