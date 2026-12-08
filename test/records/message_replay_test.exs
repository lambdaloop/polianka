defmodule Polianka.Records.MessageReplayTest do
  @moduledoc """
  Gate 3: replays a trace of the proposed design (S/quint/recs.qnt, `quint run --mbt --seed=1` on the base
  base, crash_points and hub_gone scenarios, trimmed to the message fields `log` msg/turn, `taken`, `modelGot`, `wState`) through the real
  message reconciler and checks the page status and model hand counts after every step.

  recs.qnt wraps every action in `go` (or `fault`; `step` when the trace ends), so the driver maps a step by its state diff:
  a message showing up (web send or TUI msg) -> `Message.send`; `taken` gains m (REQ_FIRST) -> reconcile until
  running; a `turn` m record -> reconcile until done (one hand, then the delivery read).
  """
  use ExUnit.Case, async: true
  alias Polianka.Test.D1Monitors

  alias Polianka.Records.{Message, Sql, Store}
  alias Polianka.Test.QuintReplay, as: R

  @fixtures ~w(base crash_points hub_gone)
  @topic "t1"
  @owner "node:t1"

  setup do
    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Sql.create!(db)
    store = {:conn, db}
    {:ok, ag} = Agent.start_link(fn -> %{hands: %{}, delivered: MapSet.new()} end)
    %{store: store, agent: ag}
  end

  for scen <- @fixtures do
    @scen scen
    test "the proposed-design #{scen} trace replays through the message reconciler", ctx do
      mapping = %{
        actions: Map.new(~w(init go fault step), &{&1, fn s -> go(s) end}),
        project: &project/1,
        observe: &observe/1
      }

      assert R.run(Path.expand("fixtures/d1_msg_#{@scen}.itf.json", __DIR__), mapping, ctx) == :ok
      # the trace delivers every message it sends, each handed to the model once
      assert Enum.all?(Store.list(ctx.store, kind: "message", half: "request"), &(&1.state == "done"))
      assert D1Monitors.violations(ctx.store) == []
    end
  end

  # c14 section 3 item 3: QUINT_TRACES=<dir of recs.qnt traces, or of scenario dirs>. A sampled trace can end
  # mid-delivery, so only the per-step agreement and the monitors are checked, not that every message is done.
  @tag :replay
  @tag timeout: :infinity
  test "every trace in QUINT_TRACES replays" do
    mapping = %{
      actions: Map.new(~w(init go fault step), &{&1, fn s -> go(s) end}),
      project: &project/1,
      observe: &observe/1
    }

    failures =
      R.corpus(__MODULE__, "QUINT_TRACES", fn f ->
        {:ok, db} = Exqlite.Sqlite3.open(":memory:")
        Sql.create!(db)
        {:ok, ag} = Agent.start_link(fn -> %{hands: %{}, delivered: MapSet.new()} end)
        ctx = %{store: {:conn, db}, agent: ag}

        try do
          with :ok <- R.run(f, mapping, ctx) do
            case D1Monitors.violations(ctx.store) do
              [] -> :ok
              v -> {:error, %{reason: :monitor, violations: v}}
            end
          end
        after
          Agent.stop(ag)
          Exqlite.Sqlite3.close(db)
        end
      end)

    assert failures == []
  end

  # ---- mapping ----

  def go(%{prev: prev, next: next, ctx: ctx}) do
    before = msgs(prev)

    for m <- Enum.sort(msgs(next)), m not in before do
      {:ok, _} = Message.send(ctx.store, "lili", @topic, id(m), %{"op" => "prompt", "sid" => "s#{m}", "cmd" => %{}})
    end

    for m <- Enum.sort(taken(next)), m not in taken(prev), do: drive(ctx, m, "running")
    for m <- Enum.sort(turns(next)), m not in turns(prev), do: drive(ctx, m, "done")
    []
  end

  def project(state) do
    turns = turns(state)
    taken = taken(state)
    got = get_in(state, ["s", "modelGot"]) || %{}

    Map.new(msgs(state), fn m ->
      status =
        cond do
          m in turns -> "delivered"
          m in taken -> "sending"
          true -> "queued"
        end

      {m, {status, Map.get(got, m, 0)}}
    end)
  end

  def observe(%{store: store, agent: ag}) do
    hands = Agent.get(ag, & &1.hands)

    store
    |> Store.list(kind: "message", half: "request")
    |> Map.new(fn r ->
      m = r.id |> String.trim_leading("m") |> String.to_integer()
      {m, {Message.status(r), Map.get(hands, r.id, 0)}}
    end)
  end

  # ---- driver: one reconcile pass at a time, as the runner does ----

  defp drive(ctx, m, stop, n \\ 0) do
    rec = Store.get(ctx.store, "message", id(m), "request")
    st = state(ctx)

    cond do
      rec.state == stop ->
        :ok

      n > 6 ->
        flunk("message #{m} stuck at #{rec.state} (wanted #{stop})")

      true ->
        result = Message.reconcile(rec, Message.fetch({"message", id(m)}, st), st)
        {:ok, _} = Message.finish(rec, result, %{store: ctx.store, writer: @owner, key: {"message", id(m)}})
        drive(ctx, m, stop, n + 1)
    end
  end

  defp state(%{store: store, agent: ag}) do
    %{
      store: store,
      hand: fn r ->
        Agent.update(ag, fn a ->
          %{a | hands: Map.update(a.hands, r.id, 1, &(&1 + 1)), delivered: MapSet.put(a.delivered, r.id)}
        end)

        {:ok, %{"accepted" => true}}
      end,
      delivered?: fn r -> Agent.get(ag, &MapSet.member?(&1.delivered, r.id)) end
    }
  end

  # ---- model readers ----

  defp id(m), do: "m#{m}"
  defp log(state), do: get_in(state, ["s", "log"]) || []
  defp ids(state, k), do: for(%{"k" => ^k, "id" => id} <- log(state), into: MapSet.new(), do: id)
  defp turns(state), do: ids(state, "turn")
  defp taken(state), do: (state && get_in(state, ["s", "taken"])) || MapSet.new()

  # a message exists once the web sent it (wState) or it is in the topic log (TUI msg)
  defp msgs(nil), do: MapSet.new()
  defp msgs(state), do: MapSet.union(ids(state, "msg"), MapSet.new(Map.keys(get_in(state, ["s", "wState"]) || %{})))
end
