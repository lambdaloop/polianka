defmodule Polianka.Upgrade.CodeChangeTest do
  @moduledoc """
  Every module in test/state_shapes.snapshot is a long-lived process whose state survives a hot reload.
  The snapshot gate forces a @vsn bump when a state struct changes. This test makes sure the bump comes
  with a working code_change: each module is handed the state of the previous version and must return
  `{:ok, state}` in the current shape. Removing a code_change clause (or its fallback) fails it.
  """
  use ExUnit.Case, async: true

  @snapshot Path.expand("../state_shapes.snapshot", __DIR__)

  # Modules that are not a process with a state of their own, or whose state is rebuilt on start.
  # Each needs a reason: a module that holds state across a reload belongs in the test below.
  @no_state %{
    Polianka.Egress.Conn => "connection process: owns a socket, restarted by the listener on upgrade",
    Polianka.Egress.Supervisor => "supervisor: no state to migrate, children keep their own",
    Polianka.Edge.TopicSup => "supervisor of one TopicEdge: no state of its own, the child keeps its own",
    Polianka.Edge.Node => "supervisor of the node's processes: no state of its own",
    Polianka.Topic.Cell => "supervisor: no state to migrate, children keep their own",
    Polianka.Egress.Policy => "plain struct held inside other states, not a process"
  }

  # Previous-state examples where the generic "same map with an older vsn" is not what the module reads.
  @old_state %{
    Polianka.Edge.SessionTable => %{tab: :old_tab, db: nil, dirty: MapSet.new(), index?: false, ref: nil},
    Polianka.Root.DevRepo => %{repo: "/tmp/r", debounce: 1000, max_delay: 5000, pending: nil, timer: nil},
    Polianka.Jcode.LaunchGate => %{slots: 4, held: %{}, q: :queue.new()},
    Polianka.Edge.Runtime.JobsFeed => %{sid: "s1", jobs: nil},
    Polianka.Edge.Tick.Server => %{target: nil, msg: :tick, ms: 1000},
    Polianka.Edge.Node.Env => %{vsn: 1, inst: :old_node, db: nil, tab: nil},
    Polianka.Edge.Node.Tick => %{vsn: 2, inst: :old_node, st: %{vsn: 2, o: [], topic: "t", tasks: %{}}},
    Polianka.Jcode.Conn => %{vsn: 2, sock: nil, owner: nil, buf: "", next_id: 1, frames: 0, paused: true},
    Polianka.EdgeLink.Client => %{vsn: 1, o: %{}, db: nil, sock: nil, buf: "", up: false, acked: 0, sent: 0, pending: %{}, down_since: 0},
    Polianka.EdgeLink.Local => %{vsn: 1, edge: "e1", handler: nil, cmds: %{}, loaded: true, q: [], run: %{}, since: 0},
    Polianka.Session.Budget => %{vsn: 2, id: "s1", fails: [1], gen: 1, roles: MapSet.new([:server]), counted: 0, mons: %{}, now: &System.monotonic_time/0},
    Polianka.Root.Server => %{vsn: 1, o: [], obl: %{}},
    Polianka.Egress.Listener => %{vsn: 1, cfg: %{policy: %Polianka.Egress.Policy{}}},
    Polianka.EdgeLink.Core => %{vsn: 1, store: Polianka.EventStore, blob_opts: nil, edge_info: %{}},
    Polianka.Actions.Server => %{deps: %{}},
    Polianka.Session.Server => %Polianka.Session.Server.Data{id: "s1", vsn: 6},
    # v2: no :tools (the reply cache and parked io of agent tool calls, added in v3)
    # v3: the projection a plain map of tables on the heap, a per-topic rows cache (v4 moved both into Topic.Tables)
    Polianka.Topic.Server => %{vsn: 3, topic: "t_cc_old", seq: 0, proj: %{tables: %{}, aux: %{}, errors: []}},
    # v1: the bare serializer %{topic, io, server}; v2 holds the topic-scoped State as a plain keys-map, v3 as a struct
    Polianka.Edge.TopicEdge => %{vsn: 2, o: [], topic: "t", io: %{}, server: nil, tasks: %{}}
  }

  @shapes (for line <- File.read!(@snapshot) |> String.split("\n", trim: true),
               not String.starts_with?(line, "#"),
               [mod, "vsn=" <> vsn, "fields=" <> fields] <- [String.split(line, " ", parts: 3)] do
             {Module.concat([mod]), String.to_integer(vsn), if(fields == "-", do: [], else: String.split(fields, ","))}
           end)

  @external_resource @snapshot

  test "the snapshot lists the process modules" do
    assert length(@shapes) >= 20
  end

  for {mod, vsn, fields} <- @shapes do
    @mod mod
    @vsn_now vsn
    @fields fields
    test "#{inspect(mod)} migrates the state of the previous version" do
      check(@mod, @vsn_now, @fields)
    end
  end

  defp check(mod, vsn_now, fields) do
    Code.ensure_loaded!(mod)

    case Map.fetch(@no_state, mod) do
      {:ok, reason} ->
        assert is_binary(reason)

      :error ->
        old_vsn = max(vsn_now - 1, 0)
        old = Map.get(@old_state, mod) || %{vsn: old_vsn}

        result =
          cond do
            function_exported?(mod, :code_change, 3) -> apply(mod, :code_change, [old_vsn, old, []])
            function_exported?(mod, :code_change, 4) -> apply(mod, :code_change, [old_vsn, :sys_state, old, []])
            true -> flunk("#{inspect(mod)} holds state (snapshot vsn=#{vsn_now}) but defines no code_change/3 or /4")
          end

        assert {:ok, new} = elem_state(result), "#{inspect(mod)}.code_change returned #{inspect(result)}"
        assert is_map(new)
        if mod == Polianka.Topic.Server, do: assert(%{replies: %{}, parked: %{}} = new.tools)

        if fields != [] do
          # a struct state: every key of the current struct exists after the migration
          keys = new |> Map.delete(:__struct__) |> Map.keys() |> Enum.map(&Atom.to_string/1)
          missing = fields -- keys
          assert missing == [], "#{inspect(mod)} state lacks #{inspect(missing)} after code_change"
        end
    end
  end

  # code_change/4 (sys state) returns {:ok, sys_state, data}; code_change/3 returns {:ok, state}.
  defp elem_state({:ok, _sys, data}), do: {:ok, data}
  defp elem_state(other), do: other
end
