defmodule Polianka.Records.GrantSyncTest do
  @moduledoc """
  Lane C hub side: `GrantFold.sync/2` wants a `grant` record (owner the topic's machine) for each grant of a topic
  whose grant switch is not "old", and the welcome stops carrying grants of "new" topics (issue #4: no lapse
  between welcome and records).
  """
  use ExUnit.Case, async: false

  @moduletag :capture_log

  alias Polianka.EdgeLink.{Core, GrantFold}
  alias Polianka.EventStore
  alias Polianka.Records.{Store, Switch}

  setup do
    dir = Path.join(System.tmp_dir!(), "pe-gsync-#{System.unique_integer([:positive])}")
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

    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, store: store}
  end

  defp created(gid, topic),
    do: %{
      "type" => "grant.changed",
      "payload" => %{
        "op" => "created",
        "grant" => gid,
        "class" => "jobs",
        "scope" => %{"topic" => topic, "pattern" => "p"}
      }
    }

  defp revoked(gid), do: %{"type" => "grant.changed", "payload" => %{"op" => "revoked", "grant" => gid}}

  defp hello(edge),
    do: %{
      "type" => "topic.hello",
      "payload" => %{"host" => edge, "edge" => edge, "native" => true, "topic" => %{"id" => "x"}}
    }

  defp fold(store, c \\ nil) do
    {:ok, c} = GrantFold.advance(store, c)
    c
  end

  defp wanted(store, gid), do: Store.get(store, "grant", gid, "wanted")

  test "old topics get no records; shadow and new topics get one per grant, owned by the topic's machine", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = EventStore.append(s, "tb", [hello("edge2"), created("gb", "tb")])
    {:ok, _} = EventStore.append(s, "tc", [created("gc", "tc")])

    c = fold(s)
    assert %{wanted: 0, errors: 0} = GrantFold.sync(s, c)
    assert wanted(s, "ga") == nil

    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    {:ok, _} = Switch.set(s, "lili", "grant", "tb", "shadow")
    assert %{wanted: 2, errors: 0, skipped: 1} = GrantFold.sync(s, c)

    assert %{
             owner: "machine:edge1",
             topic: "ta",
             version: 1,
             data: %{"mode" => "new", "state" => "active", "class" => "jobs"}
           } =
             wanted(s, "ga")

    assert %{owner: "machine:edge2", data: %{"mode" => "shadow"}} = wanted(s, "gb")
    # unhosted topic: stays on the welcome path
    assert wanted(s, "gc") == nil

    # idempotent: nothing changed, nothing written
    assert %{wanted: 0, same: 2} = GrantFold.sync(s, c)
    assert wanted(s, "ga").version == 1
  end

  test "a revoke and a host move are new versions of the same record", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    c = fold(s)
    GrantFold.sync(s, c)

    {:ok, _} = EventStore.append(s, "ta", [hello("edge2")])
    c = fold(s, c)
    assert %{wanted: 1} = GrantFold.sync(s, c)
    assert %{owner: "machine:edge2", version: 2} = wanted(s, "ga")

    {:ok, _} = EventStore.append(s, "ta", [revoked("ga")])
    c = fold(s, c)
    assert %{wanted: 1} = GrantFold.sync(s, c)
    assert %{version: 3, data: %{"state" => "revoked"}} = wanted(s, "ga")
  end

  test "rolling a topic back to old keeps writing the mode, so the machine stops applying", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    c = fold(s)
    GrantFold.sync(s, c)
    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "old")
    assert %{wanted: 1} = GrantFold.sync(s, c)
    assert %{data: %{"mode" => "old"}} = wanted(s, "ga")
  end

  test "an edge that reads grant records is welcomed without the grants of new topics", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = EventStore.append(s, "tb", [hello("edge1"), created("gb", "tb")])
    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    assert ["gb"] == welcome_ids(s, Switch.caps())
    # an edge without the grant cap keeps the welcome path for every topic
    assert ["ga", "gb"] == welcome_ids(s, ["records/1"])
  end

  test "register sends no caps today: an old edge keeps every grant in its welcome", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = EventStore.append(s, "tb", [hello("edge1"), created("gb", "tb")])
    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    name = {:via, Registry, {Polianka.Registry, {:core_gsync, make_ref()}}}
    {:ok, _} = Core.start_link(name: name, store: s)
    assert {:ok, %{grants: rows}} = Core.register("edge1", self(), name)
    assert Enum.sort(Enum.map(rows, & &1["id"])) == ["ga", "gb"]
  end

  test "register passes the hello caps: an edge that reads grant records skips new topics", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = EventStore.append(s, "tb", [hello("edge1"), created("gb", "tb")])
    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    name = {:via, Registry, {Polianka.Registry, {:core_gsync, make_ref()}}}
    {:ok, _} = Core.start_link(name: name, store: s)
    assert {:ok, %{grants: rows}} = Core.register("edge1", self(), name, %{"caps" => Switch.caps()})
    assert Enum.map(rows, & &1["id"]) == ["gb"]
    # caps that are not a list of strings count as none: every grant stays in the welcome
    assert {:ok, %{grants: rows}} = Core.register("edge1", self(), name, %{"caps" => "records/1"})
    assert Enum.sort(Enum.map(rows, & &1["id"])) == ["ga", "gb"]
  end

  test "the hub tick does nothing until a grant switch record exists", %{store: s} do
    {:ok, _} = EventStore.append(s, "ta", [hello("edge1"), created("ga", "ta")])
    {:ok, _} = GrantFold.sync_async(s, nil)
    refute_receive {:grants_folded, _}, 300

    {:ok, _} = Switch.set(s, "lili", "grant", "ta", "new")
    {:ok, _} = GrantFold.sync_async(s, nil)
    assert_receive {:grants_folded, %GrantFold{}}, 2_000
    assert eventually(fn -> wanted(s, "ga") != nil end)
  end

  defp welcome_ids(s, caps) do
    ref = make_ref()
    :ok = GrantFold.reply_async({self(), ref}, %{}, "edge1", s, nil, caps)
    assert_receive {^ref, {:ok, %{grants: rows}}}, 2_000
    rows |> Enum.map(& &1["id"]) |> Enum.sort()
  end

  defp eventually(fun, n \\ 100) do
    cond do
      fun.() -> true
      n == 0 -> false
      true -> Process.sleep(20) && eventually(fun, n - 1)
    end
  end

  test "a broken store makes sync count an error, never raise", %{store: s} do
    c = fold(s)
    assert %{errors: 1} = GrantFold.sync({:conn, :not_a_db}, %{c | grants: %{"g" => %{"topic" => "t"}}})
  end
end
