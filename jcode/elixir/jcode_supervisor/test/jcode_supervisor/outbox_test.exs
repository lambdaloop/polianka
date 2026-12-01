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

  test "held marks persist next to the queue, keep the first time, go with the ack", %{path: path} do
    box = Enum.reduce(1..3, Outbox.load(path), &Outbox.push(&2, event(&1)))
    refute File.exists?(Outbox.held_path(path))
    box = box |> Outbox.hold("e1", 1_000) |> Outbox.hold("e1", 5_000) |> Outbox.hold("e3", 2_000)
    box = Outbox.hold(box, "missing", 1_000)
    assert box.held == %{"e1" => 1_000, "e3" => 2_000}
    # the queue file is unchanged: plain DeliverReq bodies
    assert path |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1) ==
             Enum.map(1..3, &event/1)

    again = Outbox.load(path)
    assert Outbox.held?(again, "e1") and Outbox.held?(again, "e3") and not Outbox.held?(again, "e2")
    assert Enum.map(Outbox.expired(again, 2_500, 1_000), & &1["event_id"]) == ["e1"]
    assert Enum.map(Outbox.expired(again, 3_000, 1_000), & &1["event_id"]) == ~w(e1 e3)

    again = again |> Outbox.ack("e1") |> Outbox.ack("e2")
    assert Outbox.load(path).held == %{"e3" => 2_000}
    Outbox.ack(again, "e3")
    refute File.exists?(Outbox.held_path(path))
    assert Outbox.load(path).held == %{}
  end

  @tag :capture_log
  test "an old queue without held marks loads, stale and bad marks are ignored", %{path: path} do
    Enum.reduce(1..2, Outbox.load(path), &Outbox.push(&2, event(&1)))
    assert Outbox.load(path).held == %{}
    File.write!(Outbox.held_path(path), JSON.encode!(%{"e1" => 7, "gone" => 8, "e2" => "x"}))
    assert Outbox.load(path).held == %{"e1" => 7}
    File.write!(Outbox.held_path(path), "{not json")
    box = Outbox.load(path)
    assert box.held == %{} and length(Outbox.events(box)) == 2
  end
end
