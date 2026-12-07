defmodule Polianka.Records.GrantRecordsTest do
  @moduledoc """
  Lane C: `grant` records. Machine side: `Polianka.Broker.Grants.Reconciler` applies wanted grants to the
  projection file, `Grants.applied/2` reads them at call time. Regressions: issue #4 (standing grants lapse),
  issue #11 (grants lost at node restart), "access allowed but not applied" (GrantAppliedByNextCall).
  """
  use ExUnit.Case, async: true

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Broker.Grants
  alias Polianka.Records.{Runner, Shadow, Store, Switch}

  @k "grant"
  @owner "machine:h1"

  setup do
    dir = Path.join(System.tmp_dir!(), "rec-grants-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, path: Path.join(dir, "broker_grants.json")}
  end

  defp payload(gid, topic, extra \\ %{}) do
    Grants.created_payload(
      Map.merge(
        %{"grant" => gid, "class" => "access", "topic" => topic, "scope" => %{"access" => %{"read" => ["/data"]}}},
        extra
      )
    )
  end

  # the row the hub's fold has for this grant (reduce of the event, topic from the event)
  defp hub_row(gid, topic, extra \\ %{}),
    do: Grants.reduce(%{}, %{"topic" => topic, "payload" => payload(gid, topic, extra)})[gid]

  defp want(store, gid, topic, mode, opts \\ []) do
    row = opts[:row] || hub_row(gid, topic)
    data = Grants.record_data(row, mode)
    data = if s = opts[:state], do: Map.put(data, "state", s), else: data
    f = %{topic: topic, owner: opts[:owner] || @owner, data: data}
    f = if v = opts[:expect], do: Map.put(f, :expect, v), else: f
    {:ok, r} = Store.want(store, "hub", @k, gid, f)
    r
  end

  defp runner(store, path, opts \\ []) do
    start_runner(
      store,
      Keyword.merge(
        [reconciler: Grants.Reconciler, state: %{path: path}, owner: @owner, kinds: [@k]],
        opts
      )
    )
  end

  defp file(path), do: Grants.load(path)

  for backend <- [:conn, :event_store] do
    describe "reconciler on #{backend}" do
      setup do
        {:ok, store: start_store(unquote(backend))}
      end

      test "new mode: a wanted grant lands in the projection file, a revoke closes it", %{store: s, path: p} do
        runner(s, p)
        want(s, "g1", "t1", "new")
        assert %{state: "ok", reason: "applied", data: %{"state" => "active"}} = await_seen(s, @k, "g1", 1)
        assert %{"state" => "open", "topic" => "t1", "class" => "access"} = file(p)["g1"]
        assert Grants.row_key(file(p)["g1"]) == Grants.row_key(hub_row("g1", "t1"))
        recs = Polianka.Records.Store.list(s, kind: @k, topic: "t1")
        assert Polianka.Records.Monitors.check("GrantWithinWanted", recs, %{topic: "t1", kind: @k}) == []

        want(s, "g1", "t1", "new", state: "revoked")
        assert %{data: %{"state" => "revoked"}} = await_seen(s, @k, "g1", 2)
        assert file(p)["g1"]["state"] == "revoked"
        assert Grants.list(p) == []
      end

      test "a closed row is never reopened by an older wanted version", %{store: s, path: p} do
        Grants.record(p, payload("g1", "t1"))
        Grants.record(p, Grants.revoked_payload("g1"))
        runner(s, p)
        want(s, "g1", "t1", "new")
        assert %{data: %{"state" => "revoked"}} = await_seen(s, @k, "g1", 1)
        assert file(p)["g1"]["state"] == "revoked"
      end

      test "ending the record answers gone and closes the row", %{store: s, path: p} do
        runner(s, p)
        want(s, "g1", "t1", "new")
        await_seen(s, @k, "g1", 1)
        {:ok, _} = Store.finish(s, "hub", @k, "g1", "revoked")
        assert %{state: "gone"} = await_seen(s, @k, "g1", 2)
        assert file(p)["g1"]["state"] == "revoked"
      end

      test "old mode leaves the file alone, shadow mode only compares", %{store: s, path: p} do
        runner(s, p)
        Grants.record(p, payload("g1", "t1"))
        Grants.record(p, Grants.revoked_payload("g1"))
        want(s, "g1", "t1", "old")
        assert %{reason: "old mode"} = await_seen(s, @k, "g1", 1)
        want(s, "g2", "t1", "shadow")
        assert %{reason: "shadow differs", data: %{"same" => false}} = await_seen(s, @k, "g2", 1)
        # a revoked grant the old projection never had: both grant nothing
        want(s, "g4", "t1", "shadow", state: "revoked")
        assert %{reason: "shadow same"} = await_seen(s, @k, "g4", 1)
        # old mode left the revoked row as the old path wrote it, shadow wrote nothing
        assert Map.keys(file(p)) == ["g1"]
        assert file(p)["g1"]["state"] == "revoked"

        # the old path writes the same grant: shadow now agrees
        Grants.record(p, payload("g3", "t1"))
        want(s, "g3", "t1", "shadow")
        assert %{reason: "shadow same", data: %{"same" => true}} = await_seen(s, @k, "g3", 1)
      end

      test "lost hints: the timer pull still applies", %{store: s, path: p} do
        runner(s, p, hint_filter: drop_hints(:all), pull_ms: 50)
        want(s, "g1", "t1", "new")
        assert %{state: "ok"} = await_seen(s, @k, "g1", 1)
      end

      test "records owned by another machine are left alone", %{store: s, path: p} do
        %{runner: r} = runner(s, p)
        want(s, "g1", "t1", "new", owner: "machine:h2")
        :ok = Runner.pull(r)
        assert Store.get(s, @k, "g1", "seen") == nil
        assert file(p) == %{}
      end

      test "issue #11: a projection lost at restart is re-applied from the durable records", %{store: s, path: p} do
        %{runner: r} = runner(s, p, id: :first)
        want(s, "g1", "t1", "new")
        await_seen(s, @k, "g1", 1)
        stop_supervised!(:first)
        # the node restarts without its projection (EROFS worktree, wiped state)
        :ok = Polianka.Persist.delete(:broker_grants, p)
        assert file(p) == %{}

        # the grant still applies at call time while nothing has re-run (GrantNoLapse)
        assert ["g1"] == for(g <- Grants.applied("t1", path: p, store: s), do: g["id"])

        refute Process.alive?(r)
        %{runner: r2} = runner(s, p, id: :second)
        :ok = Runner.sweep(r2)
        assert eventually(fn -> file(p)["g1"]["state"] == "open" end)
      end
    end
  end

  describe "applied/2 (read at call time)" do
    setup do
      {:ok, store: start_store(:conn)}
    end

    test "old mode (no records) reads the projection file, topic-less grants included", %{store: s, path: p} do
      Grants.record(p, payload("g1", "t1"))
      Grants.record(p, payload("g2", "t2"))
      Grants.record(p, payload("gall", nil))
      assert ["g1", "gall"] == ids(Grants.applied("t1", path: p, store: s))
    end

    test "new mode: a grant or revoke is in effect at the next call, before any reconcile", %{store: s, path: p} do
      Grants.record(p, payload("gall", nil))
      want(s, "g1", "t1", "new")
      # GrantAppliedByNextCall: no runner ran, the file has no g1, the next read has it
      assert ["g1", "gall"] == ids(Grants.applied("t1", path: p, store: s))
      want(s, "g1", "t1", "new", state: "revoked", expect: 1)
      assert ["gall"] == ids(Grants.applied("t1", path: p, store: s))
    end

    test "new mode: topic access reads the applied grants", %{store: s, path: p} do
      want(s, "g1", "t1", "new")
      [g] = Grants.applied("t1", path: p, store: s)
      assert get_in(g, ["scope", "access"]) == %{"read" => ["/data"]}
    end

    test "shadow mode returns the file and counts the diff", %{store: s, path: p} do
      topic = "t-shadow-#{System.unique_integer([:positive])}"
      Shadow.reset(@k, topic)
      want(s, "g1", topic, "shadow")
      assert [] == Grants.applied(topic, path: p, store: s)
      # the old projection lacks the grant: explained (a host no edge welcome fills), not a diff
      assert %{differ: 0, explained: 1} = Shadow.report(@k, topic)

      Grants.record(p, payload("g1", topic))
      assert ["g1"] == ids(Grants.applied(topic, path: p, store: s))
      assert %{same: 1, differ: 0} = Shadow.report(@k, topic)

      # a row on both sides that differs is never explained
      Grants.record(p, payload("g1", topic, %{"class" => "publish"}))
      Grants.applied(topic, path: p, store: s)
      assert %{differ: 1} = Shadow.report(@k, topic)
    end

    test "shadow: the hub fold's sid and topic in fields are not a diff", %{store: s, path: p} do
      topic = "t-shadow-#{System.unique_integer([:positive])}"
      Shadow.reset(@k, topic)
      row = hub_row("g1", topic, %{"session" => "s1"})
      row = put_in(row, ["fields", "sid"], "s1")
      want(s, "g1", topic, "shadow", row: row)
      Grants.record(p, payload("g1", topic, %{"session" => "s1"}))
      assert ["g1"] == ids(Grants.applied(topic, path: p, store: s))
      assert %{same: 1, differ: 0} = Shadow.report(@k, topic)
    end

    test "rollback reads the file whatever the records say", %{store: s, path: p} do
      want(s, "g1", "t1", "new")
      Polianka.Config.put_test(:records_rollback, true)
      assert [] == Grants.applied("t1", path: p, store: s)
    end
  end

  test "an unreadable projection is an error, so the runner retries and writes nothing" do
    w = %Polianka.Records.Record{
      kind: @k,
      id: "g1",
      half: "wanted",
      topic: "t1",
      version: 1,
      state: "active",
      data: %{"mode" => "new"}
    }

    assert {:error, "projection unreadable: :not_running"} =
             Grants.Reconciler.reconcile(%{wanted: w, seen: nil}, {:error, "projection unreadable: :not_running"}, nil)
  end

  describe "modes and rollback" do
    setup do
      {:ok, store: start_store(:conn)}
    end

    test "a record without data.mode is old: the reconciler leaves the file, applied/2 reads it", %{store: s, path: p} do
      data = "g1" |> hub_row("t1") |> Grants.record_data("new") |> Map.delete("mode")
      {:ok, w} = Store.want(s, "hub", @k, "g1", %{topic: "t1", owner: @owner, data: data})
      Grants.record(p, payload("g1", "t1"))
      st = %{path: p}

      assert {:ok, "old mode", %{}} =
               Grants.Reconciler.reconcile(%{wanted: w, seen: nil}, Grants.Reconciler.fetch({@k, "g1"}, st), st)

      # revoked on the file: old mode reads the file, not the (active) record
      Grants.record(p, Grants.revoked_payload("g1"))
      assert [] == Grants.applied("t1", path: p, store: s)
    end

    test "a malformed record is skipped by applied/2 and refused by the reconciler", %{store: s, path: p} do
      bad = %{"mode" => "new", "state" => "active", "fields" => "not a map"}
      {:ok, w} = Store.want(s, "hub", @k, "gbad", %{topic: "t1", owner: @owner, data: bad})
      want(s, "g1", "t1", "new")
      assert ["g1"] == ids(Grants.applied("t1", path: p, store: s))
      st = %{path: p}

      assert {:error, "malformed grant record: " <> _} =
               Grants.Reconciler.reconcile(%{wanted: w, seen: nil}, Grants.Reconciler.fetch({@k, "gbad"}, st), st)

      assert file(p) == %{}
    end

    test "the reconciler under the rollback flag applies nothing new but hands a missing row back", %{store: s, path: p} do
      w = want(s, "g1", "t1", "new")
      Polianka.Config.put_test(:records_rollback, true)
      st = %{path: p}

      assert {:ok, "old mode, handed back", %{"state" => "active"}} =
               Grants.Reconciler.reconcile(%{wanted: w, seen: nil}, Grants.Reconciler.fetch({@k, "g1"}, st), st)

      assert file(p)["g1"]["state"] == "open"
      # the row is there now: rollback leaves it to the old path
      Grants.record(p, Grants.revoked_payload("g1"))

      assert {:ok, "old mode", %{}} =
               Grants.Reconciler.reconcile(%{wanted: w, seen: nil}, Grants.Reconciler.fetch({@k, "g1"}, st), st)

      assert file(p)["g1"]["state"] == "revoked"
    end

    test "switching a topic back to old hands its open records to the projection file", %{store: s, path: p} do
      runner(s, p)
      {:ok, _} = Switch.set(s, "lili", @k, "t1", "new")
      want(s, "g1", "t1", Switch.mode(s, @k, "t1"))
      assert %{reason: "applied"} = await_seen(s, @k, "g1", 1)
      # the projection is lost while the topic runs new: only the records hold the grant
      :ok = Polianka.Persist.delete(:broker_grants, p)
      assert ["g1"] == ids(Grants.applied("t1", path: p, store: s))

      {:ok, _} = Switch.set(s, "lili", @k, "t1", "old")
      want(s, "g1", "t1", Switch.mode(s, @k, "t1"), expect: 1)
      assert %{reason: "old mode, handed back"} = await_seen(s, @k, "g1", 2)
      assert file(p)["g1"]["state"] == "open"
      # the old path reads the file and still has the grant
      assert ["g1"] == ids(Grants.applied("t1", path: p, store: s))
    end
  end

  defp ids(rows), do: rows |> Enum.map(& &1["id"]) |> Enum.sort()

  defp eventually(fun, n \\ 100) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(20) && eventually(fun, n - 1)
    end
  end
end
