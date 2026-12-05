defmodule Polianka.Tools.Hub.DelegatedWakeTest do
  # global :edge_core app env: not async
  use ExUnit.Case, async: false
  alias Polianka.EdgeLink.Core
  alias Polianka.EventStore
  alias Polianka.Projection
  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub

  @moduletag :tmp_dir
  @topic "tp_dwake"
  @root "s_root"
  @kid "s_kid"
  @now "2026-11-22T12:00:00Z"

  setup %{tmp_dir: dir} do
    {:ok, store} =
      EventStore.start_link(
        path: Path.join(dir, "core.db"),
        name: nil,
        segment_ms: nil,
        disk_ms: nil,
        backup_hour: nil,
        lock_wait: 2_000
      )

    core = :dwake_core
    start_supervised!(%{id: core, start: {Core, :start_link, [[name: core, store: store]]}})
    Application.put_env(:polianka, :test_edge_core, core)
    on_exit(fn -> Application.delete_env(:polianka, :test_edge_core) end)
    me = self()
    pid = spawn(fn -> fwd(me) end)
    {:ok, _} = Core.register("ws1", pid, core)
    :ok
  end

  defp fwd(me) do
    receive do
      {:edge_push, f} ->
        for g <-
              (case f do
                 %{"t" => "cmds", "items" => is} -> Enum.map(is, &Map.put(&1, "t", "cmd"))
                 g -> [g]
               end),
            do: send(me, {:pushed, g})

        fwd(me)

      _ ->
        fwd(me)
    end
  end

  defp proj(delegation, settings \\ %{}, host \\ "ws1") do
    ev = fn n, type, node, p ->
      %{
        "id" => "e#{n}",
        "seq" => n,
        "rowid" => n,
        "type" => type,
        "topic" => @topic,
        "node" => node,
        "ts" => @now,
        "received_at" => @now,
        "payload" => p
      }
    end

    [
      ev.(1, "topic.hello", @root, %{
        "topic" => %{
          "id" => @topic,
          "name" => "dw",
          "root_session" => @root,
          "host" => host,
          "settings" => Map.merge(%{"delegation" => delegation}, settings)
        }
      }),
      ev.(2, "session.spawned", @root, %{
        "session" => %{"id" => @root, "name" => "manager", "host" => host, "role" => "manager"}
      }),
      ev.(3, "session.spawned", @kid, %{
        "session" => %{"id" => @kid, "name" => "kid", "parent" => @root, "host" => host}
      })
    ]
    |> Enum.reduce(Projection.new(), &Projection.apply(&2, &1))
  end

  defp ask(id, cls),
    do: %{
      "id" => id,
      "session" => @kid,
      "node" => @kid,
      "status" => "open",
      "irreversible_class" => cls,
      "takeaway" => "approve the widget spec"
    }

  @d %{
    "id" => "D1",
    "by" => "human",
    "until" => "2026-11-23T00:00:00Z",
    "sessions" => ["kid"],
    "classes" => [],
    "include" => ["build_spec"]
  }

  # The wake text is the follow_up message pushed to the root session; the return value is only the cmd id.
  defp woken(result) do
    assert {:ok, _} = result

    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "rpc" => %{"type" => "follow_up", "message" => m}}}}

    m
  end

  test "a delegated card wakes the manager with an hub_approve hint, once per card" do
    assert {:ok, "msg:card" <> _} = Hub.wake_for_delegated_card(proj(@d), @topic, ask("a_1", "build_spec"), @now)

    assert_receive {:pushed,
                    %{"cmd" => %{"op" => "rpc", "session" => @root, "rpc" => %{"type" => "follow_up", "message" => m}}}}

    assert m =~ "a_1"
    assert m =~ ~s(hub_approve{ask: "a_1", option: "approve"})
    # the same card does not wake twice
    Hub.wake_for_delegated_card(proj(@d), @topic, ask("a_1", "build_spec"), @now)
    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
  end

  test "a card with no host connected is not counted as woken" do
    assert {:error, :no_host} = Hub.wake_for_delegated_card(proj(@d, %{}, nil), @topic, ask("a_6", "build_spec"), @now)

    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
  end

  test "a message to a session with no host is queued, not delivered" do
    ctx = %{proj: proj(@d, %{}, nil), topic: @topic, key: "k_nohost", edge: nil}
    assert {:ok, :queued_no_host} = Hub.EdgeIo.deliver(ctx, @kid, "follow_up", "x")

    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100
  end

  test "a spec card wakes the manager with no delegation, unless the topic turns specs_to_manager off" do
    assert {:ok, _} = Hub.wake_for_delegated_card(proj(nil), @topic, ask("a_3", "build_spec"), @now)

    assert_receive {:pushed, %{"cmd" => %{"op" => "rpc", "session" => @root, "rpc" => %{"message" => m}}}}

    assert m =~ ~s(hub_approve{ask: "a_3", option: "approve"})

    off = proj(nil, %{"specs_to_manager" => false})
    assert {:error, :not_wakeable} = Hub.wake_for_delegated_card(off, @topic, ask("a_4", "build_spec"), @now)
    refute_receive {:pushed, _}, 100
  end

  test "cards that stay Lili's wake nobody" do
    assert {:error, :not_wakeable} = Hub.wake_for_delegated_card(proj(@d), @topic, ask("a_2", "action"), @now)
    refute_receive {:pushed, _}, 100
  end

  test "access-v2-fix: map-valued card fields (takeaway, session name) do not crash the wake" do
    a =
      ask("a_5", "build_spec")
      |> Map.put("takeaway", %{"text" => "approve the map spec"})
      |> Map.put("access", %{"session_name" => %{"name" => "kid"}})

    line = woken(Hub.wake_for_delegated_card(proj(@d), @topic, a, @now))
    assert line =~ "approve the map spec"
    assert line =~ "kid:"
    assert Hub.wake_text(%{"x" => 1}) =~ "x"
  end

  @grant %{
    "policy_id" => "pol_tg",
    "topic" => @topic,
    "d12_class" => "access",
    "scope" => %{"access" => %{"jobs" => true}},
    "expires_at" => nil,
    "max_uses" => nil,
    "uses" => 0,
    "last_used_at" => nil,
    "state" => "open",
    "created_at" => "2024-11-20T00:00:00Z",
    "created_by" => "human",
    "grant_id" => "g_tg"
  }

  defp routed(id, add),
    do:
      ask(id, "access")
      |> Map.put("access", %{"op" => "request", "route" => "manager", "session" => @kid, "add" => add, "current" => %{}})

  defp refuse(ask, why), do: update_in(ask, ["access", "refusal"], fn _ -> why end)

  test "a routed request wakes the manager with no delegation; a refused broad write wakes it to decline" do
    p = Db.replace(proj(nil), "grants", @grant)
    line = woken(Hub.wake_for_delegated_card(p, @topic, routed("a_r1", %{"jobs" => true}), @now))
    assert line =~ "under the topic's approval mode"
    assert line =~ ~s(hub_approve{ask: "a_r1", option: "allow"})

    assert line =~ "a_r1"

    # a broad write the manager may not grant wakes it only to decline, with the refusal
    refused = refuse(routed("a_r2", %{"write" => ["/"]}), "a broad write (/, *, ~)")
    line2 = woken(Hub.wake_for_delegated_card(p, @topic, refused, @now))
    assert line2 =~ "outside your bounds"
    assert line2 =~ ~s(hub_approve{ask: "a_r2", option: "deny"})

    assert line2 =~ "a_r2"
  end

  defp move_card(id, route, dir) do
    acc = %{
      "op" => "topic_move",
      "session" => @root,
      "topic" => @topic,
      "dir" => dir,
      "to" => dir <> "/dw",
      "hash" => "h"
    }

    ask(id, "access")
    |> Map.merge(%{"session" => @root, "node" => @root})
    |> Map.put("access", if(route, do: Map.put(acc, "route", route), else: acc))
  end

  test "a folder move card inside Lili's topic grant wakes the manager; one routed to Lili, or out of the grant, does not" do
    g = put_in(@grant, ["scope", "access"], %{"write" => ["/srv/shared/**"]})
    p = Db.replace(proj(nil), "grants", g)
    line = woken(Hub.wake_for_delegated_card(p, @topic, move_card("a_m1", "manager", "/srv/shared/x"), @now))
    assert line =~ ~s(hub_approve{ask: "a_m1", option: "allow"})

    assert {:error, :not_wakeable} =
             Hub.wake_for_delegated_card(p, @topic, move_card("a_m2", nil, "/srv/shared/x"), @now)

    assert {:error, :not_wakeable} =
             Hub.wake_for_delegated_card(p, @topic, move_card("a_m3", "manager", "/srv/elsewhere"), @now)

    refute_receive {:pushed, %{"cmd" => %{"op" => "rpc"}}}, 100

    ctx = %{proj: p, topic: @topic}
    assert :ok = Hub.MoveCards.check(move_card("a_m1", "manager", "/srv/shared/x"), "allow", ctx)
    assert :ok = Hub.MoveCards.check(move_card("a_m3", "manager", "/srv/elsewhere"), "deny", ctx)
    assert {:error, why} = Hub.MoveCards.check(move_card("a_m2", nil, "/srv/shared/x"), "allow", ctx)
    assert why =~ "she answers"
    assert {:error, _} = Hub.MoveCards.check(move_card("a_m3", "manager", "/srv/elsewhere"), "allow", ctx)
  end
end
