defmodule Polianka.Broker.RunRowTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.RunRow

  @now 1_800_000_000
  defp iso(t), do: t |> DateTime.from_unix!() |> DateTime.to_iso8601()

  defp rec(attrs \\ %{}),
    do:
      Map.merge(
        %{
          "id" => "br_1",
          "session" => "n1",
          "topic" => "t1",
          "argv" => ["sh", "-c", "cd /w/x && git status"],
          "state" => "asked",
          "created_at" => iso(@now - 42)
        },
        attrs
      )

  describe "label" do
    test "is the shell command with cd and env noise stripped" do
      assert RunRow.label(rec()) == "git status"

      assert RunRow.label(rec(%{"argv" => ["sh", "-c", "cd /a; FOO=1 BAR=2 mix test test/x.exs"]})) ==
               "mix test test/x.exs"
    end

    test "is one line of at most 60 characters" do
      cmd = "echo " <> String.duplicate("a", 100) <> "\nmore"
      label = RunRow.label(rec(%{"argv" => ["sh", "-c", cmd]}))
      assert String.length(label) == 60
      assert String.ends_with?(label, "…")
      refute label =~ "\n"
    end
  end

  describe "detached launches" do
    test "a setsid nohup command that backgrounds itself is detected" do
      assert RunRow.detached?("setsid nohup mix run x.exs > /tmp/x.log 2>&1 &")
    end

    test "a plain command, a chained command or a redirect is not detached" do
      refute RunRow.detached?("mix test && echo ok")
      refute RunRow.detached?("nohup mix run x.exs 2>&1")
      refute RunRow.detached?("git status")
    end
  end

  describe "payload" do
    test "a command waiting for approval is a live row showing the wait" do
      p = RunRow.payload(rec(), iso(@now))

      assert %{
               id: "run:br_1",
               node: "n1",
               kind: "run",
               name: "git status",
               status: "running",
               last_line: "waiting for approval",
               started_at: started,
               ended_at: nil,
               deleted: false
             } = p

      assert started == iso(@now - 42)
    end

    test "a started command is running, a finished one is done with its exit code" do
      assert %{status: "running", last_line: "running"} =
               RunRow.payload(rec(%{"state" => "started"}), iso(@now))

      done = rec(%{"state" => "done", "result" => %{"exit" => 0}, "finished_at" => iso(@now - 5)})
      assert %{status: "done", last_line: "done exit 0", ended_at: ended} = RunRow.payload(done, iso(@now))
      assert ended == iso(@now - 5)

      failed = rec(%{"state" => "done", "result" => %{"exit" => 2}, "finished_at" => iso(@now - 5)})
      assert %{status: "done", last_line: "failed exit 2"} = RunRow.payload(failed, iso(@now))
    end

    test "a denied, lost or exit-less command ends with its outcome" do
      assert %{status: "done", last_line: "denied"} =
               RunRow.payload(rec(%{"state" => "denied"}), iso(@now))

      assert %{status: "done", last_line: "failed, lost on restart"} =
               RunRow.payload(rec(%{"state" => "unknown"}), iso(@now))

      assert %{status: "done", last_line: "failed, not run"} =
               RunRow.payload(rec(%{"state" => "failed"}), iso(@now))

      assert %{status: "done", last_line: "failed"} =
               RunRow.payload(rec(%{"state" => "done", "result" => %{"exit" => nil}}), iso(@now))
    end

    test "a detached launch is labelled launched, not running" do
      detached = %{"argv" => ["sh", "-c", "setsid nohup mix run x.exs > /tmp/x.log 2>&1 &"]}

      assert %{last_line: "launching"} =
               RunRow.payload(rec(Map.merge(detached, %{"state" => "started"})), iso(@now))

      assert %{status: "done", last_line: "launched"} =
               RunRow.payload(
                 rec(Map.merge(detached, %{"state" => "done", "result" => %{"exit" => 0}})),
                 iso(@now)
               )
    end

    test "a command without a session has no row" do
      assert RunRow.payload(rec(%{"session" => nil}), iso(@now)) == nil
    end
  end
end
