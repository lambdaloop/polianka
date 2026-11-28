defmodule Polianka.Tools.Hub.SpawnLaunch do
  @moduledoc """
  The pieces of a `hub_spawn` launch: the session.spawned payload, the edge command that
  starts the process, the events a launch appends and the first-start bounds of a topic.
  """

  alias Polianka.Projection.Db
  alias Polianka.Tools.Hub.{Lookup, SessionReports}
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  # the launch goes to the host edge's link as an idempotent command (key = the session id)
  @doc false
  def route(ctx, a, plan, name, sid, p, host) do
    case host &&
           edge_command(
             host,
             "spawn:" <> sid,
             %{
               "op" => "spawn",
               "session" => sid,
               "spawn" => p["spawn"],
               "name" => name,
               "topic" => ctx.topic,
               "parent" => ctx.session,
               "role" => plan.role,
               "mode" => plan.mode,
               "access" => plan.access,
               "settings" => plan[:settings],
               "model" => a["model"],
               "thinking" => a["thinking"]
             }
             |> Map.merge(first_start_bounds(ctx, a, plan)),
             600_000
           ) do
      nil -> :ok
      {:ok, _} -> :ok
      e -> e
    end
  end

  @doc false
  def payload(ctx, a, plan, name, sid, host) do
    parent = Lookup.get(ctx, "sessions", ctx.session)

    s =
      %{
        "id" => sid,
        "name" => name,
        "title" => a["title"],
        "parent" => ctx.session,
        "depth" => (parent["depth"] || 0) + 1,
        "kind" => a["harness"] || "jcode",
        "status" => if(host, do: "starting", else: "idle"),
        "model" => a["model"],
        "thinking" => a["thinking"],
        "mode" => plan.mode,
        "role" => plan.role,
        "settings" => plan[:settings],
        "created_at" => ctx.ts
      }
      |> Enum.reject(fn {_, v} -> v == nil end)
      |> Map.new()
      # C8: session.spawned carries the resolved access; the sandbox state follows in the edge's sandbox.changed
      |> Map.merge(%{"access" => plan.access, "sandbox" => nil})

    p = %{
      "session" => s,
      "task_card_ref" => nil,
      "task_excerpt" => a["task"] && trunc(a["task"], 300),
      "actor" => ctx.session,
      "spawn" => Map.take(a, ~w(task context done_when access start thread waiting_on effort))
    }

    if host, do: Map.put(p, "host", host), else: p
  end

  @doc false
  def events(ctx, a, name, sid, p, prop) do
    waits =
      a["waiting_on"] |> List.wrap() |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.map(&%{"session" => &1})

    resolved =
      if prop,
        do:
          [
            ev(
              ctx,
              3,
              "session.proposal_resolved",
              %{
                "proposal" => prop["id"],
                "parent" => prop["node"],
                "name" => name,
                "outcome" => "started",
                "session" => sid,
                "via" => "start",
                "ask" => prop["ask"]
              },
              "started #{name}"
            )
          ] ++
            if(prop["ask"] && open_ask?(ctx, prop["ask"]),
              do: [ev(ctx, 4, "ask.cancelled", %{"ask" => prop["ask"], "reason" => "started"})],
              else: []
            ),
        else: []

    [
      ev(ctx, 0, "session.spawned", p, "spawned #{name}"),
      SessionReports.seed_report(
        ctx,
        1,
        sid,
        a["title"] || name,
        a["task"],
        a["done_when"],
        Polianka.Settings.family_of_row(p["session"])
      )
    ] ++
      if(waits != [], do: [on(ev(ctx, 2, "session.status", %{"node" => sid, "waiting_on" => waits}), sid)], else: []) ++
      resolved
  end

  # Rule 3: Lili's Start card on a topic with no approved bounds yet is the bounds card: answering
  # Start also saves the proposed bounds (topic folder + the start's write folders) as the topic's
  # project roots, once. Later sessions of the topic then launch inside them with no card.
  @doc false
  def first_start_bounds(ctx, a, plan) do
    topic = Db.get(ctx.proj, "topics", ctx.topic)
    set = topic["settings"] || %{}

    with true <- ctx[:actor] == "human" and truthy?(a["start"]),
         [] <- Polianka.ProjectRoots.paths(set),
         [_ | _] = paths <- Polianka.Access.Bounds.proposed(topic["folder"] || ctx.cwd, plan.access) do
      %{"bounds" => paths}
    else
      _ -> %{}
    end
  end
end
