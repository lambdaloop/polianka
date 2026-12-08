defmodule Polianka.Records.GrantReplayTest do
  @moduledoc """
  Lane C trace replay (spec c13): Quint traces of the records model (`dev/sessions/records-build/quint/recs.qnt`,
  proposed variants base / crash_points / move / hub_gone) replayed against the grant records, the machine
  reconciler and `Grants.applied/2`.

  The fixture `fixtures/grant_traces.json` holds the grant fields of each trace state (see `gen_grant_traces.py`).
  Mapping, by diffing consecutive states:

    * the hub appends to `grants` -> hub wants a new version. Value 1 keeps (or opens) the grant, value 0 revokes
      it. A 1 after a 0 is a new grant id, as `grant` makes a new `gr_` id after a revoke.
    * `gVer` moves -> the machine pulls: every wanted grant is reconciled and answered.
    * `fault` -> the machine restarts and loses its projection (issue #11): the projection is deleted and the
      restart sweep reconciles again every record it had answered (records it had not answered yet wait for the
      next pull, as gVal in the model keeps the last pulled value).

  Checked after every step: the grant open at call time (`applied`) is the hub's latest value
  (GrantWithinWanted, GrantAppliedByNextCall, GrantNoLapse, NoWriteOutsideGrant), the projection holds what the
  machine last pulled (gVal), and the wanted version count is the hub's grant list. At the end a final pull leaves
  every record answered at its wanted version (GrantConverges).
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Broker.Grants
  alias Polianka.Persist
  alias Polianka.Records.{Record, Store}
  alias Polianka.Test.QuintReplay

  @k "grant"
  @owner "machine:h1"
  @topic "t1"
  @fixture Path.join(__DIR__, "fixtures/grant_traces.json")
  @external_resource @fixture

  @traces if File.exists?(@fixture), do: @fixture |> File.read!() |> JSON.decode!() |> Map.fetch!("traces"), else: []

  test "the fixture has 1000 traces and every model monitor stays zero" do
    assert length(@traces) >= 1000

    for t <- @traces, s <- t["states"] do
      assert {s["lapses"], s["badWrites"], s["staleDenies"]} == {0, 0, 0}, "#{t["scen"]} #{t["seed"]}/#{t["n"]}"
      assert s["gVer"] <= length(s["grants"])
    end
  end

  test "every trace replays against grant records" do
    for {t, i} <- Enum.with_index(@traces) do
      res = replay_trace(t)
      assert res == :ok, "trace #{i} (#{t["scen"]} seed #{t["seed"]} n #{t["n"]}): #{inspect(res)}"
    end
  end

  # c14 section 3 item 3: QUINT_TRACES=<dir of full recs.qnt traces, or of scenario dirs>, each cut down to the
  # grant fields as gen_grant_traces.py does
  @tag :replay
  @tag timeout: :infinity
  test "every trace in QUINT_TRACES replays" do
    failures = QuintReplay.corpus(__MODULE__, "QUINT_TRACES", &replay_trace(%{"states" => compact(&1)}))
    assert failures == []
  end

  @keep ~w(grants gVer gVal lapses badWrites staleDenies)
  defp compact(path) do
    path
    |> QuintReplay.load!()
    |> Enum.reduce({[], nil}, fn st, {out, last} ->
      row = Map.take(st["s"], @keep)
      fault = st["mbt::actionTaken"] == "fault"
      if row != last or fault, do: {[Map.put(row, "fault", fault) | out], row}, else: {out, last}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp replay_trace(t) do
    store = start_store(:conn)
    path = Path.join(System.tmp_dir!(), "rec-grant-replay-#{System.unique_integer([:positive])}.json")
    ctx = %{store: store, path: path, run: :ets.new(:run, [:public])}
    :ets.insert(ctx.run, gid: "g0", gids: ["g0"], last: [], hist: [])

    try do
      states = Enum.map(t["states"], &Map.put(&1, "mbt::actionTaken", if(&1["fault"], do: "fault", else: "step")))
      [first | _] = states
      hub(ctx, first["grants"])
      pull(ctx, first["gVer"])

      with :ok <- QuintReplay.run(states, mapping(), ctx) do
        # GrantConverges: a last pull answers every record at its wanted version
        pull(ctx, length(List.last(states)["grants"]))

        case for gid <- gids(ctx),
                 (s = QuintReplay.seen_version(store, @k, gid)) != (w = QuintReplay.wanted_version(store, @k, gid)),
                 do: {gid, s, w} do
          [] -> :ok
          stale -> {:error, %{reason: :not_converged, stale: stale}}
        end
      end
    after
      Persist.delete(:broker_grants, path)
      :ets.delete(ctx.run)
      {:conn, db} = store
      Exqlite.Sqlite3.close(db)
    end
  end

  defp mapping do
    %{
      actions: %{
        "step" => fn st ->
          hub(st.ctx, st.next["grants"])
          if st.next["gVer"] != st.prev["gVer"], do: pull(st.ctx, st.next["gVer"])
          []
        end,
        "fault" => fn st ->
          hub(st.ctx, st.next["grants"])
          Persist.delete(:broker_grants, st.ctx.path)
          pull(st.ctx, :answered)
          []
        end
      },
      project: fn s ->
        %{applied: List.last(s["grants"]) == 1, pulled: s["gVal"] == 1, versions: length(s["grants"])}
      end,
      observe: fn ctx ->
        applied = Grants.applied(@topic, store: ctx.store, path: ctx.path)
        open = Enum.filter(Grants.list(ctx.path), &(&1["topic"] == @topic))
        versions = ctx |> gids() |> Enum.map(&QuintReplay.wanted_version(ctx.store, @k, &1)) |> Enum.sum()

        %{applied: applied != [], pulled: open != [], versions: versions}
      end
    }
  end

  # hub side: write a wanted version for every grant value the hub appended since the last call
  defp hub(ctx, grants) do
    [last: last] = :ets.lookup(ctx.run, :last)

    grants
    |> Enum.drop(length(last))
    |> Enum.reduce(last, fn v, done ->
      [gid: gid] = :ets.lookup(ctx.run, :gid)
      prev = List.last(done)

      gid =
        if v == 1 and prev == 0 do
          new = "g#{length(gids(ctx))}"
          :ets.insert(ctx.run, gid: new, gids: gids(ctx) ++ [new])
          new
        else
          gid
        end

      state = if v == 1, do: "active", else: "revoked"
      w = want(ctx.store, gid, state)
      [hist: hist] = :ets.lookup(ctx.run, :hist)
      :ets.insert(ctx.run, hist: hist ++ [w])
      done ++ [v]
    end)
    |> then(&:ets.insert(ctx.run, last: &1))
  end

  defp gids(ctx), do: ctx.run |> :ets.lookup(:gids) |> Keyword.fetch!(:gids)

  defp want(store, gid, state) do
    payload =
      Grants.created_payload(%{
        "grant" => gid,
        "class" => "access",
        "topic" => @topic,
        "scope" => %{"access" => %{"read" => ["/data"]}}
      })

    row = Grants.reduce(%{}, %{"topic" => @topic, "payload" => payload})[gid]
    data = row |> Grants.record_data() |> Map.put("state", state)
    {:ok, w} = Store.want(store, "hub", @k, gid, %{topic: @topic, owner: @owner, data: data})
    w
  end

  # machine side: reconcile each grant at the newest version among the first `n` hub writes (the model pulls
  # version gVer, which can lag the latest); :answered re-applies what was already answered (the restart sweep)
  defp pull(ctx, n) do
    st = %{path: ctx.path}
    hist = ctx.run |> :ets.lookup(:hist) |> Keyword.fetch!(:hist)
    for w <- targets(ctx, hist, n), do: answer(ctx, st, w)
  end

  defp targets(ctx, hist, :answered) do
    for %Record{id: gid} = w <- hist,
        seen <- [Store.get(ctx.store, @k, gid, "seen")],
        seen != nil and seen.seen_version == w.version,
        do: w
  end

  defp targets(_ctx, hist, n),
    do: hist |> Enum.take(n) |> Enum.group_by(& &1.id) |> Enum.map(fn {_, ws} -> List.last(ws) end)

  defp answer(ctx, st, %Record{id: gid, version: v} = w) do
    item = %{wanted: w, seen: Store.get(ctx.store, @k, gid, "seen")}

    case Grants.Reconciler.reconcile(item, Grants.Reconciler.fetch({@k, gid}, st), st) do
      {:ok, reason, data} -> see(ctx.store, gid, v, "ok", reason, data)
      {:seen, state, reason, data} -> see(ctx.store, gid, v, state, reason, data)
      other -> flunk("reconcile #{gid} v#{v}: #{inspect(other)}")
    end
  end

  defp see(store, gid, v, state, reason, data) do
    {:ok, _} = Store.see(store, @owner, @k, gid, %{seen_version: v, state: state, reason: reason, data: data})
  end
end
