defmodule Polianka.Root.StatefulGoldenTest do
  @moduledoc "Golden: obligations, wake budget, manager queue vs the TS reference (fixtures/expected_stateful.json)."
  use ExUnit.Case, async: true
  alias Polianka.Root.{MgrQueue, Obligations, Wakes}

  @dir Path.join(__DIR__, "fixtures")
  @inp @dir |> Path.join("input_stateful.json") |> File.read!() |> JSON.decode!()
  @exp @dir |> Path.join("expected_stateful.json") |> File.read!() |> JSON.decode!()

  test "obligations" do
    @inp["obligations"]
    |> Enum.zip(@exp["obligations"])
    |> Enum.each(fn {sc, exp} ->
      now = sc["now"]

      v = %{
        root_sid: sc["root_sid"],
        asks: sc["asks"],
        actions_queued: sc["actions_queued"],
        children: sc["children"],
        store: sc["store"]
      }

      assert Obligations.list(v, now) == exp["list"]
      assert Obligations.lines(v, nil, now) == exp["lines_all"]
      assert Map.new(sc["lines_for"], &{&1, Obligations.lines(v, &1, now)}) == exp["lines_for"]
      assert Map.new(sc["lines_for"], &{&1, Obligations.for_session(v, &1, now)}) == exp["for_session"]
      {over, store} = Obligations.take_overdue(v, now)
      assert Enum.map(over, & &1["id"]) == exp["overdue"]
      {again, store} = Obligations.take_overdue(%{v | store: store}, now)
      assert Enum.map(again, & &1["id"]) == exp["overdue_again"]
      assert store["nudged"] |> Map.keys() |> Enum.sort() == exp["nudged_keys"]
    end)
  end

  test "wakes" do
    @inp["wakes"]
    |> Enum.zip(@exp["wakes"])
    |> Enum.each(fn {sc, exp} ->
      {counts_logs, recs} =
        Enum.map_reduce(sc["record"], sc["recs"], fn r, recs ->
          {n, log, recs} = Wakes.record(recs, r["source"], r["detail"], r["now"])
          {{n, log}, recs}
        end)

      assert Enum.map(counts_logs, &elem(&1, 0)) == exp["counts"]
      assert Enum.map(counts_logs, &elem(&1, 1)) == exp["logs"]
      assert recs == exp["recs"]
      assert Map.new(Wakes.by_source(recs, sc["query_now"])) == exp["by_source"]
      assert Wakes.count(recs, sc["query_now"]) == exp["count"]
    end)
  end

  test "manager queue" do
    @inp["queue"]
    |> Enum.zip(@exp["queue"])
    |> Enum.each(fn {sc, exp} ->
      q0 = MgrQueue.new(group_wait_ms: sc["group_wait_ms"]) |> MgrQueue.start()
      acc0 = %{q: q0, now: sc["start"], ready: true, sent: []}

      {trace, _} =
        Enum.map_reduce(sc["ops"], acc0, fn op, a ->
          a = if op["now"] != nil, do: %{a | now: op["now"]}, else: a
          a = if op["ready"] != nil, do: %{a | ready: op["ready"]}, else: a
          fail = op["fail"] == true
          send = fn b -> if fail, do: raise("boom"), else: Process.put(:sent, b) end
          Process.delete(:sent)

          opts = [
            now: a.now,
            ready: a.ready,
            send: send,
            force: op["force"] == true,
            id: "mq#{length(a.sent)}_#{a.now}"
          ]

          {r, q} =
            case op["op"] do
              "add" ->
                {nil, MgrQueue.add(a.q, op["item"])}

              "drop" ->
                MgrQueue.drop(a.q, op["key"])

              "flush" ->
                MgrQueue.flush(a.q, opts)

              "confirm" ->
                MgrQueue.confirm(a.q, if(op["batch"] != nil, do: Enum.at(a.sent, op["batch"])["id"], else: "nope"))

              "sweep" ->
                {nil, ts_sweep(a.q, opts, sc["redeliver_ms"])}

              "tick" ->
                {nil, a.q}
            end

          sent = if b = Process.get(:sent), do: a.sent ++ [b], else: a.sent
          a = %{a | q: q, sent: sent}

          row = %{
            "r" => r,
            "pending" => Enum.map(q.pending, & &1["key"]),
            "inflight" => length(q.inflight),
            "sent" => Enum.map(sent, fn b -> Enum.map(b["items"], & &1["key"]) end)
          }

          {row, a}
        end)

      assert trace == exp
    end)
  end

  # the TS reference resent unconfirmed batches after redeliver_ms; the Elixir queue no longer does (the command log
  # redelivers), so the golden replays that step here only to keep the reference scenarios intact
  defp ts_sweep(q, opts, redeliver_ms) do
    sent_ms = &(Polianka.Root.Text.parse_iso_ms(&1["sent_at"]) || 0)
    {stale, keep} = Enum.split_with(q.inflight, &(opts[:now] - sent_ms.(&1) > redeliver_ms))
    q = if stale != [], do: MgrQueue.requeue(%{q | inflight: keep}, stale), else: q
    if q.pending != [], do: elem(MgrQueue.flush(q, opts), 1), else: q
  end
end
