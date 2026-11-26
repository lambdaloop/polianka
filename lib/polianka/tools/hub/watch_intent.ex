defmodule Polianka.Tools.Hub.WatchIntent do
  @moduledoc "Builders for the watch tools (watches.ts register/unregister) and the intent tools (root.ts intent_begin/intent_end)."
  import Polianka.Tools.Hub.Common,
    only: [ev: 4, ev: 5, ok: 3, oid: 2, trunc: 2, blank?: 1, root?: 1, descendant?: 2, default: 2]

  alias Polianka.Tools.Hub.Lookup
  alias Polianka.Projection.Db

  def build("hub_watch", a, ctx), do: hub_watch(a, ctx)
  def build("hub_unwatch", a, ctx), do: hub_unwatch(a, ctx)
  def build("hub_watches", a, ctx), do: hub_watches(a, ctx)
  def build("intent_begin", a, ctx), do: intent_begin(a, ctx)
  def build("intent_end", a, ctx), do: intent_end(a, ctx)

  defp hub_watch(a, ctx) do
    if blank?(a["name"]) or a["check"] == nil do
      {:error, "hub_watch: name and check are required"}
    else
      id = oid(ctx, "w")

      w = %{
        "id" => id,
        "owner" => ctx.session,
        "name" => a["name"],
        "title" => a["title"],
        "spec" => Map.put(a, "cwd", a["cwd"] || ctx.cwd),
        "state" => "armed",
        "guard" => a["guard"] || "jobs",
        "created_at" => ctx.ts
      }

      ok(
        [
          ev(ctx, 0, "watch.registered", w, "watch #{a["name"]}"),
          ev(ctx, 1, "session.status", %{"status_detail" => "watch #{id} #{a["name"]}"})
        ],
        "Watch #{id} (#{a["name"]}) armed. You will be woken when it fires.",
        %{"id" => id}
      )
    end
  end

  defp hub_unwatch(a, ctx) do
    w = Lookup.get(ctx, "watches", a["id"])

    cond do
      w == nil or w["state"] == "removed" ->
        {:error, "hub_unwatch: unknown watch #{a["id"]}"}

      w["owner"] != ctx.session and not descendant?(ctx, w["owner"]) ->
        {:error, "hub_unwatch: not your watch"}

      true ->
        ok(
          [ev(ctx, 0, "watch.removed", %{"watch" => w["id"], "reason" => a["reason"] || "removed by its owner"})],
          "Watch #{w["name"]} removed.",
          %{"ok" => true}
        )
    end
  end

  defp hub_watches(a, ctx) do
    if a["reset_guard"] in [nil, "", false] do
      ws =
        Db.where(
          ctx.proj,
          "watches",
          &(&1["topic"] == ctx.topic and (a["all"] == true or &1["state"] not in ["removed", "done", "failed"]))
        )
        |> Enum.sort_by(& &1["id"])

      ok([], Enum.map_join(ws, "\n", &"#{&1["id"]} #{&1["name"]} [#{&1["state"]}]") |> default("No watches."), %{
        "count" => length(ws)
      })
    else
      {:error, "hub_watches: reset_guard is handled by the edge Watches"}
    end
  end

  # intents (root.ts intent_begin/intent_end)
  defp intent_begin(a, ctx) do
    action =
      if a["action"] in ~w(compute_submit download upload publish data_delete custom), do: a["action"], else: "custom"

    det = a["details"] || %{}
    det = Map.put_new(det, "summary", trunc(det["cmd"] || action, 120))
    id = oid(ctx, "i")

    ok(
      [
        ev(ctx, 0, "intent.recorded", %{
          "id" => id,
          "node" => ctx.session,
          "action" => action,
          "auto" => false,
          "details" => det,
          "ts" => ctx.ts
        })
      ],
      "Intent #{id} recorded. Call intent_end({id:\"#{id}\", outcome}) when it completes.",
      %{"id" => id}
    )
  end

  defp intent_end(a, ctx) do
    rec = Lookup.get(ctx, "intents", a["id"])

    cond do
      rec == nil ->
        {:error, "intent_end: unknown intent #{a["id"]}"}

      rec["node"] != ctx.session and not root?(ctx) ->
        {:error, "intent_end: only the session that began it (or the manager) may end it"}

      a["outcome"] not in ~w(ok failed launched) ->
        {:error, "intent_end: outcome: ok | failed | launched"}

      true ->
        p = %{
          "intent" => rec["id"],
          "outcome" => a["outcome"],
          "evidence" => a["evidence"],
          "extracted" => a["extracted"] || %{}
        }

        ok([ev(ctx, 0, "intent.completed", p)], "Intent #{rec["id"]} #{a["outcome"]}.", %{"ok" => true})
    end
  end
end
