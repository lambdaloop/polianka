defmodule Polianka.PagesReplayTest do
  @moduledoc """
  Gate 3 for lane L: Quint traces of `quint/recs.qnt` (design "proposed", node pages on) replayed against the view
  tables and the page cursor. The model has one `step` action, so the mapping works by state diff (answers.md Q5):

    * rows appended to `log`         -> transcript entities written into the topic store (the view triggers fire)
    * `dispSub` lost (fault pubsub)   -> nothing: the page does not depend on a subscription
    * `cacheOk` lost (fault cache)    -> the page drops its cursor; the next show rebuilds from the store
    * `shownN` grows by d             -> one cursor pull of at most d rows (a live delta or a timer pull)

  After every step the rows the page shows must equal the model's `shownN` (DisplayNoHole along the way,
  DisplayCurrent at the drain). Fixtures: `quint run --mbt --out-itf` on `gen/proposed__base.qnt`.
  """
  use ExUnit.Case, async: true

  alias Polianka.EventStore.Sql
  alias Polianka.Pages.{PageCursor, Views}
  alias Polianka.Test.QuintReplay

  @fixtures Path.wildcard(Path.expand("fixtures/pages_*.itf.json", __DIR__))

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Enum.each(Sql.schema(), &Sql.exec!(db, &1))
    Sql.migrate!(db)
    st = {:conn, db}
    {:ok, page} = Agent.start_link(fn -> %{cursor: nil, shown: 0, lost: false} end)
    %{store: st, db: db, page: page}
  end

  test "fixtures are present" do
    assert length(@fixtures) >= 2
  end

  for path <- Path.wildcard(Path.expand("fixtures/pages_*.itf.json", __DIR__)) do
    @path path
    test "replay #{Path.basename(path)}", ctx do
      fun = &step(&1, ctx)

      mapping = %{
        actions: %{"init" => fun, "go" => fun, "step" => fun, "fault" => fun},
        project: &project/1,
        observe: &observe/1
      }

      assert :ok = QuintReplay.run(@path, mapping, %{store: ctx.store, page: ctx.page})
      # the drain reached DisplayCurrent: the page shows every row the store has
      %{shown: shown} = observe(%{page: ctx.page, store: ctx.store})
      assert shown == written(ctx.store) and shown > 0
    end
  end

  # c14 section 3 item 3: QUINT_TRACES=<dir of recs.qnt traces, or of scenario dirs>
  @tag :replay
  @tag timeout: :infinity
  test "every trace in QUINT_TRACES replays" do
    failures =
      QuintReplay.corpus(__MODULE__, "QUINT_TRACES", fn f ->
        {:ok, db} = Exqlite.Sqlite3.open(":memory:")
        Enum.each(Sql.schema(), &Sql.exec!(db, &1))
        Sql.migrate!(db)
        {:ok, page} = Agent.start_link(fn -> %{cursor: nil, shown: 0, lost: false} end)
        ctx = %{store: {:conn, db}, db: db, page: page}
        fun = &step(&1, ctx)
        mapping = %{actions: Map.new(~w(init go step fault), &{&1, fun}), project: &project/1, observe: &observe/1}

        try do
          QuintReplay.run(f, mapping, %{store: ctx.store, page: page})
        after
          Agent.stop(page)
          Exqlite.Sqlite3.close(db)
        end
      end)

    assert failures == []
  end

  def project(next), do: %{shown: next["s"]["shownN"], no_hole: true}

  def observe(%{page: page, store: st}) do
    shown = Agent.get(page, & &1.shown)
    %{shown: shown, no_hole: shown <= written(st)}
  end

  defp step(%{prev: nil}, _ctx), do: []

  defp step(%{prev: %{"s" => a}, next: %{"s" => b}}, ctx) do
    for {row, i} <- b["log"] |> Enum.with_index() |> Enum.drop(length(a["log"])), do: put(ctx.db, row, i)
    if a["cacheOk"] and not b["cacheOk"], do: Agent.update(ctx.page, &%{&1 | cursor: nil, lost: true})
    if b["shownN"] > a["shownN"], do: show(ctx, b["shownN"] - a["shownN"], b["shownN"])
    []
  end

  # a pull: a lost page rebuilds from the store (a cursor from 0, up to the rows the model shows)
  defp show(%{store: st, page: page}, d, target) do
    Agent.update(page, fn
      %{cursor: nil, lost: true} = p ->
        pull(%{p | cursor: %{PageCursor.start(st, "t1", "n1") | cursor: 0}, shown: 0, lost: false}, target)

      %{cursor: nil} = p ->
        pull(%{p | cursor: %{PageCursor.start(st, "t1", "n1") | cursor: 0}}, d)

      p ->
        pull(p, d)
    end)
  end

  defp pull(%{cursor: c} = p, d) do
    case PageCursor.pull(c, limit: d) do
      {:changed, c, changes} -> %{p | cursor: c, shown: p.shown + length(changes)}
      {:same, c} -> %{p | cursor: c}
    end
  end

  defp written(st) do
    {:ok, rows} = Views.page(st, "n1", nil, 10_000)
    length(rows)
  end

  defp put(db, row, i) do
    eid = "#{row["k"]}-#{row["id"]}-#{i}"
    data = Jason.encode!(%{"entry_id" => eid, "node" => "n1", "kind" => row["k"], "ord" => i})

    {:ok, _} =
      Sql.all(
        db,
        "INSERT INTO entities (kind, id, topic, data, updated_ms) VALUES ('transcript_entry', ?1, 'n1', ?2, 0)",
        ["n1/" <> eid, data]
      )
  end
end
