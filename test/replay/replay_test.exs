defmodule Polianka.ReplayTest do
  @moduledoc """
  Replays a scrubbed copy of live events and ledger entries through today's boundary readers.

  Excluded by default (`@tag :replay`). Run with `mix test --only replay`. The data lives in
  `dev/data/replay/` (gitignored): `events.scrubbed.jsonl` and `entities.scrubbed.jsonl`, written
  from a read-only byte copy of `var/data/core.db` with every string that is not a short
  identifier replaced by `x`s (shapes, types and enum-like values are kept; text and paths are
  not). The live file is never opened. Override the directory with `POLIANKA_REPLAY_DIR`.
  """
  use ExUnit.Case, async: true

  alias Polianka.Boundary.{Event, Ledger}

  @moduletag :replay
  # the checkout's own dev/data/replay, else the main checkout's when this is a worktree under dev/worktrees/<name>
  defp dir do
    [
      System.get_env("POLIANKA_REPLAY_DIR"),
      Path.expand("../../dev/data/replay", __DIR__),
      Path.expand("../../../../../dev/data/replay", __DIR__)
    ]
    |> Enum.filter(& &1)
    |> Enum.find(&File.dir?/1)
  end

  defp rows(name) do
    path = Path.join(dir() || "dev/data/replay", name)

    if File.exists?(path) do
      path |> File.stream!() |> Stream.map(&JSON.decode!/1)
    else
      flunk("missing #{path}: build the scrubbed replay copy first (see moduledoc)")
    end
  end

  test "every stored event is readable by the event parser" do
    {n, bad} =
      Enum.reduce(rows("events.scrubbed.jsonl"), {0, []}, fn row, {n, bad} ->
        ev = %{"type" => row["type"], "payload" => row["payload"]}

        case Event.parse_event(ev) do
          {:ok, _} -> {n + 1, bad}
          {:error, r} -> {n + 1, [{row["type"], r} | bad]}
        end
      end)

    assert n > 0
    assert Enum.take(Enum.frequencies(bad), 5) == [], "unreadable event shapes: #{inspect(Enum.frequencies(bad))}"
  end

  test "every stored event parses into its struct (upcast included)" do
    {n, bad} =
      Enum.reduce(rows("events.scrubbed.jsonl"), {0, []}, fn row, {n, bad} ->
        case Event.parse(%{"type" => row["type"], "payload" => row["payload"], "v" => row["v"]}) do
          {:ok, _} -> {n + 1, bad}
          {:error, r} -> {n + 1, [{row["type"], r} | bad]}
        end
      end)

    assert n > 0
    assert Enum.take(Enum.frequencies(bad), 5) == [], "unparseable events: #{inspect(Enum.frequencies(bad))}"
  end

  test "ledger entries (events and stored entities) read through the ledger parsers" do
    events =
      rows("events.scrubbed.jsonl")
      |> Stream.filter(&(&1["type"] == "ledger.appended"))
      |> Stream.map(&get_in(&1, ["payload", "entry"]))

    entities = rows("entities.scrubbed.jsonl") |> Stream.map(& &1["data"])

    entries = Stream.concat(events, entities) |> Enum.filter(&is_map/1)
    assert entries != []

    for e <- entries do
      assert match?({:ok, _}, Ledger.parse_text(e["text"])) or e["text"] == nil, "text: #{inspect(e["text"])}"
      assert match?({:ok, _}, Ledger.parse_why(e["why"])), "why: #{inspect(e["why"])}"
      assert match?({:ok, _}, Ledger.parse_takeaway(e["fields"]["takeaway"] || e["text"]))
    end
  end

  test "every ledger.appended entry parses into a LedgerEntry (or is skipped for a missing id)" do
    {n, bad} =
      rows("events.scrubbed.jsonl")
      |> Stream.filter(&(&1["type"] == "ledger.appended"))
      |> Stream.map(&get_in(&1, ["payload", "entry"]))
      |> Enum.reduce({0, []}, fn raw, {n, bad} ->
        case Polianka.Boundary.LedgerEntry.parse(raw) do
          {:error, r} -> {n + 1, [r | bad]}
          _ -> {n + 1, bad}
        end
      end)

    assert n > 0
    assert Enum.frequencies(bad) == %{}, "unparseable ledger entries: #{inspect(Enum.frequencies(bad))}"
  end

  test "every stored report doc parses into a Report struct" do
    {n, bad} =
      rows("events.scrubbed.jsonl")
      |> Stream.filter(&(&1["type"] in ["report.updated", "report.snapshot"]))
      |> Stream.map(&get_in(&1, ["payload", "report"]))
      |> Stream.filter(&is_map/1)
      |> Enum.reduce({0, []}, fn doc, {n, bad} ->
        case Polianka.Boundary.Report.parse(doc) do
          {:ok, _} -> {n + 1, bad}
          {:error, r} -> {n + 1, [r | bad]}
        end
      end)

    assert n > 0
    assert Enum.frequencies(bad) == %{}, "unparseable report docs: #{inspect(Enum.frequencies(bad))}"
  end

  test "done_when items of every stored report read through the ledger parser" do
    items =
      rows("events.scrubbed.jsonl")
      |> Stream.filter(&(&1["type"] in ["report.updated", "report.snapshot"]))
      |> Stream.flat_map(fn row ->
        blocks = get_in(row, ["payload", "report", "blocks"]) || []
        for %{"done_when" => dw} <- blocks, is_list(dw), item <- dw, do: item
      end)
      |> Enum.take(50_000)

    assert items != []
    for i <- items, do: assert(match?({:ok, %{"text" => _}}, Ledger.parse_done_when(i)), "done_when: #{inspect(i)}")
  end
end
