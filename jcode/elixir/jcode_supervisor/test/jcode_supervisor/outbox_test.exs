defmodule JcodeSupervisor.OutboxTest do
  use ExUnit.Case, async: true

  import JcodeSupervisor.TestHelpers

  alias JcodeSupervisor.Outbox

  setup do
    root = tmp_root()
    on_exit(fn -> File.rm_rf!(root) end)
    %{path: Path.join([root, "supervisor", "outbox.jsonl"])}
  end

  defp event(n),
    do: %{
      "event_id" => "e#{n}",
      "session_id" => "ses",
      "kind" => "task_done",
      "wake" => false,
      "payload" => %{"n" => n}
    }

  test "push appends lines, a reload keeps them in order, ack rewrites without the acked one", %{path: path} do
    box = Outbox.load(path)
    assert Outbox.events(box) == []
    box = Enum.reduce(1..4, box, &Outbox.push(&2, event(&1)))
    assert box |> Outbox.push(event(2)) |> Outbox.events() |> length() == 4
    assert path |> File.read!() |> String.split("\n", trim: true) |> length() == 4

    # a new supervisor reads the same queue
    again = Outbox.load(path)
    assert Enum.map(Outbox.events(again), & &1["event_id"]) == ~w(e1 e2 e3 e4)
    assert Outbox.events(again) == Enum.map(1..4, &event/1)

    again = again |> Outbox.ack("e2") |> Outbox.ack("e4") |> Outbox.ack("missing")
    assert Enum.map(Outbox.events(Outbox.load(path)), & &1["event_id"]) == ~w(e1 e3)
    refute File.exists?(path <> ".tmp")

    again = Outbox.push(again, event(5))
    assert Enum.map(Outbox.events(Outbox.load(path)), & &1["event_id"]) == ~w(e1 e3 e5)
    again |> Outbox.ack("e1") |> Outbox.ack("e3") |> Outbox.ack("e5")
    assert File.read!(path) == ""
  end

  test "a torn last line is skipped", %{path: path} do
    Outbox.load(path) |> Outbox.push(event(1)) |> Outbox.push(event(2))
    File.write!(path, ~s({"event_id":"e3","sess), [:append])
    assert Enum.map(Outbox.events(Outbox.load(path)), & &1["event_id"]) == ~w(e1 e2)
  end

  test "default path follows JCODE_HOME" do
    assert Outbox.default_path(%{"JCODE_HOME" => "/x/home"}) == "/x/home/supervisor/outbox.jsonl"
    assert Outbox.default_path(%{}) == Path.join(System.user_home!(), ".jcode/supervisor/outbox.jsonl")
  end

  test "a torn last line does not swallow the next push", %{path: path} do
    Outbox.push(Outbox.load(path), event(1))
    File.write!(path, ~s({"event_id":"e2","sess), [:append])
    box = Outbox.load(path)
    assert Enum.map(Outbox.events(box), & &1["event_id"]) == ~w(e1)
    Outbox.push(box, event(3))
    assert Enum.map(Outbox.events(Outbox.load(path)), & &1["event_id"]) == ~w(e1 e3)
  end

  @tag :capture_log
  test "write errors are logged and the events stay queued in memory", %{path: path} do
    # the outbox directory is a regular file, so every write fails
    File.mkdir_p!(Path.dirname(Path.dirname(path)))
    File.write!(Path.dirname(path), "not a dir")
    box = Outbox.load(path) |> Outbox.push(event(1)) |> Outbox.push(event(2))
    assert Enum.map(Outbox.events(box), & &1["event_id"]) == ~w(e1 e2)
    box = Outbox.ack(box, "e1")
    assert Enum.map(Outbox.events(box), & &1["event_id"]) == ~w(e2)
  end
end
