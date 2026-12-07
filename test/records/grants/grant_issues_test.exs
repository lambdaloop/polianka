defmodule Polianka.Records.GrantIssuesTest do
  @moduledoc """
  Lane C regressions, one per issue (S/issues.md). Each drives `TopicAccess.adds/2`, the call-time read a tool
  call makes, so on the code before records (cbd8ac19) each fails on its assertion:

    * #4 standing grants lapse: the welcome carries no grants (fold failed or skipped), yet the grant applies.
    * #11 grants lost at node restart: the projection is gone, the durable record still grants.
    * "access allowed but not applied": an approval is in effect at the next call, without a restart.

  One EventStore stands in for both the hub and the machine store (transport is lane G's).
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Polianka.Records.ReconcilerKit

  alias Polianka.Broker.Grants
  alias Polianka.EdgeLink.GrantFold
  alias Polianka.{EventStore, Persist, TopicAccess}
  alias Polianka.Records.{Store, Switch}

  @k "grant"
  @access %{"read" => ["/data"]}

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-gissue-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: :off,
        disk_ms: :off,
        backup_hour: :off,
        lock_wait: 2_000
      )

    # the machine's records store, as lane A wires it (a plain persistent_term, so this also runs before records)
    key = {Grants, :records_store}
    prev = :persistent_term.get(key, nil)
    :persistent_term.put(key, store)

    on_exit(fn ->
      if prev, do: :persistent_term.put(key, prev), else: :persistent_term.erase(key)
      File.rm_rf(dir)
    end)

    {:ok, store: store, path: Path.join(dir, "broker_grants.json")}
  end

  defp created(gid),
    do: %{
      "type" => "grant.changed",
      "payload" => %{
        "op" => "created",
        "grant" => gid,
        "class" => TopicAccess.class(),
        "scope" => %{"access" => @access}
      }
    }

  defp hello(edge),
    do: %{
      "type" => "topic.hello",
      "payload" => %{"host" => edge, "edge" => edge, "native" => true, "topic" => %{"id" => "x"}}
    }

  # the hub: fold the grant events and want records for switched topics (called by name: absent before records)
  defp hub_sync(store) do
    {:ok, c} = GrantFold.advance(store, nil)
    if function_exported?(GrantFold, :sync, 2), do: GrantFold.sync(store, c)
  end

  # the machine: its grant runner answers the record (absent before records: then nothing runs)
  defp machine(store, path, gid) do
    if Code.ensure_loaded?(Grants.Reconciler) do
      start_runner(store,
        id: gid,
        reconciler: Grants.Reconciler,
        state: %{path: path},
        owner: "machine:edge1",
        kinds: [@k]
      )

      await_seen(store, @k, gid, 1)
    end
  end

  defp granted?(topic, path), do: Enum.any?(TopicAccess.adds(topic, path), &(&1["read"] == ["/data"]))

  test "issue #4: the welcome carried no grants, the grant still applies", %{store: s, path: p} do
    {:ok, _} = EventStore.append(s, "t4", [hello("edge1"), created("g4")])
    {:ok, _} = Switch.set(s, "lili", @k, "t4", "new")

    # the welcome failed (grants nil), so the edge restored nothing into its projection
    assert Grants.list(p) == []
    hub_sync(s)
    machine(s, p, "g4")

    assert granted?("t4", p)
  end

  test "issue #11: grants survive a node restart that loses the projection", %{store: s, path: p} do
    {:ok, _} = EventStore.append(s, "t11", [hello("edge1"), created("g11")])
    {:ok, _} = Switch.set(s, "lili", @k, "t11", "new")
    hub_sync(s)
    # the old path's welcome restore stands in for the projection the node had before the restart
    Grants.record(
      p,
      Grants.created_payload(%{
        "grant" => "g11",
        "class" => TopicAccess.class(),
        "topic" => "t11",
        "scope" => %{"access" => @access}
      })
    )

    machine(s, p, "g11")
    assert granted?("t11", p)

    # restart: the runner dies and the projection (EROFS, wiped store) is gone
    _ = stop_supervised("g11")
    Persist.delete(:broker_grants, p)

    assert granted?("t11", p)
  end

  test "an approval is in effect at the next call, with no restart and before any reconcile", %{store: s, path: p} do
    {:ok, _} = EventStore.append(s, "tn", [hello("edge1")])
    {:ok, _} = Switch.set(s, "lili", @k, "tn", "new")
    refute granted?("tn", p)

    # approval: the hub writes the grant; no machine runner has run yet
    {:ok, _} = EventStore.append(s, "tn", [created("gn")])
    hub_sync(s)
    assert %{version: 1} = Store.get(s, @k, "gn", "wanted") || %{version: nil}

    assert granted?("tn", p)
  end
end
