defmodule Polianka.Records.Kinds do
  @moduledoc """
  Kind registry: for each record kind, its home (`:topic`, `:machine` or `:hub`), the writer roles allowed to
  write its wanted half (`deciders`), the roles that may own it (write seen / move requests), and whether it has a
  wanted or a request shape. Rule 1 (one writer per half) is enforced against this table by `Polianka.Records.Rules`.

  Writer identities are strings `"<role>"` or `"<role>:<id>"`: `lili`, `manager:<sid>`, `session:<sid>`,
  `node:<topic>`, `machine:<host>`, `hub`, `jcode:<sid>`. Lanes add their kinds here through the shared-edits queue
  (`dev/sessions/records-build/build/shared-edits.md`); tests may add kinds with `put_test_kinds/1`.
  """

  @type spec :: %{
          home: :topic | :machine | :hub,
          shape: :wanted | :request,
          deciders: [String.t()],
          owners: [String.t()],
          lane: String.t()
        }

  # Data shapes agreed between lanes (build/answers.md):
  #   grant: class, pattern, args, sid, expires_ms, via, why, state ("active" | "revoked" | "expired"),
  #     fields (projection fields map), mode ("old" | "shadow" | "new", the topic's switch mode copied by the hub)
  #   once-only requests carry `effect_key` in data
  #   message (D1, `Polianka.Records.Message.send/6`): op (rpc type: prompt|steer|follow_up|abort|...), sid,
  #     client_id, cmd (the old command frame, which carries text, args, actor, via), at, effect_key, shadow;
  #     the old expires_at is the record's deadline_ms
  #   presence (D1, `Polianka.Records.Presence`): forced, until_ms, via
  @deciders ~w(lili manager hub)

  @kinds %{
    # c10 table 1: wanted records
    "session_settings" => %{home: :topic, shape: :wanted, deciders: @deciders, owners: ~w(node), lane: "B"},
    "grant" => %{home: :hub, shape: :wanted, deciders: ~w(lili hub), owners: ~w(machine node), lane: "C"},
    "release" => %{home: :hub, shape: :wanted, deciders: ~w(lili hub), owners: ~w(machine), lane: "A"},
    "sandbox" => %{home: :machine, shape: :wanted, deciders: ~w(lili hub machine), owners: ~w(machine), lane: "A"},
    "watch" => %{home: :topic, shape: :wanted, deciders: @deciders ++ ~w(session), owners: ~w(node), lane: "J"},
    "schedule" => %{
      home: :topic,
      shape: :wanted,
      deciders: @deciders ++ ~w(session jcode),
      owners: ~w(node jcode),
      lane: "F"
    },
    "topic_home" => %{home: :hub, shape: :wanted, deciders: ~w(lili hub), owners: ~w(node), lane: "H"},
    "switch" => %{home: :topic, shape: :wanted, deciders: ~w(lili manager hub), owners: ~w(node hub), lane: "0"},
    # added from the command sort (sort.md)
    "topic_settings" => %{home: :topic, shape: :wanted, deciders: ~w(lili manager hub), owners: ~w(node), lane: "B"},
    "topic_meta" => %{home: :hub, shape: :wanted, deciders: ~w(lili manager hub), owners: ~w(hub), lane: "H"},
    "session_run" => %{
      home: :topic,
      shape: :wanted,
      deciders: ~w(lili manager session hub),
      owners: ~w(node jcode),
      lane: "E"
    },
    "presence" => %{home: :hub, shape: :wanted, deciders: ~w(lili hub), owners: ~w(hub), lane: "D1"},
    # c10 table 1: request records
    "message" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(lili manager session hub node),
      owners: ~w(node session),
      lane: "D1"
    },
    "wake" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(hub node session manager jcode),
      owners: ~w(node session jcode),
      lane: "D2"
    },
    "ask_answer" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(lili hub manager),
      owners: ~w(node session),
      lane: "D2"
    },
    "land" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(lili manager session hub),
      owners: ~w(machine node),
      lane: "E"
    },
    "prune" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(lili manager session hub),
      owners: ~w(machine node),
      lane: "E"
    },
    "action" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(lili manager session hub node),
      owners: ~w(node hub),
      lane: "E"
    },
    # node: a topic node files its forwarded hub release while its link is down (Requests.Reload.file_on_node/6)
    "reload" => %{
      home: :hub,
      shape: :request,
      deciders: ~w(lili manager hub node),
      owners: ~w(machine hub node),
      lane: "E"
    },
    "adhoc" => %{
      home: :topic,
      shape: :request,
      deciders: ~w(lili manager session hub),
      owners: ~w(machine node),
      lane: "E"
    },
    "spawn" => %{home: :topic, shape: :request, deciders: ~w(lili manager hub), owners: ~w(node machine), lane: "E"},
    "task" => %{home: :machine, shape: :request, deciders: ~w(jcode session), owners: ~w(jcode), lane: "F"},
    "handoff" => %{home: :topic, shape: :request, deciders: ~w(lili manager session hub), owners: ~w(node), lane: "E"},
    "topic_move" => %{home: :hub, shape: :request, deciders: ~w(lili hub), owners: ~w(hub node), lane: "H"},
    # added from the lane designs (build/answers.md)
    "copy_check" => %{home: :hub, shape: :wanted, deciders: ~w(hub), owners: ~w(hub), lane: "G"},
    "monitor" => %{home: :hub, shape: :wanted, deciders: ~w(hub), owners: ~w(hub machine node), lane: "I"},
    "page" => %{home: :topic, shape: :wanted, deciders: ~w(lili hub), owners: ~w(node), lane: "L"},
    "page_access" => %{home: :hub, shape: :wanted, deciders: ~w(lili hub), owners: ~w(node machine), lane: "L"}
  }

  @doc "Spec for `kind`, or nil."
  @spec get(String.t()) :: spec() | nil
  def get(kind), do: Map.get(all(), kind)

  def all, do: Map.merge(@kinds, :persistent_term.get({__MODULE__, :test}, %{}))

  def names, do: all() |> Map.keys() |> Enum.sort()

  @doc "Test hook: add or replace kinds for this VM (cleared with `put_test_kinds(%{})`)."
  def put_test_kinds(map) when is_map(map), do: :persistent_term.put({__MODULE__, :test}, map)

  def decider?(kind, writer), do: role_in?(kind, :deciders, writer)
  def owner_role?(kind, writer), do: role_in?(kind, :owners, writer)

  defp role_in?(kind, key, writer) do
    case get(kind) do
      nil -> false
      spec -> Polianka.Records.Record.role(writer) in Map.fetch!(spec, key)
    end
  end
end
