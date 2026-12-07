defmodule Polianka.Watches.Records do
  @moduledoc """
  The `watch` kind on records (spec c11, c13 modes). Per topic, `Polianka.Records.Switch.mode(store, "watch", topic)`
  picks the path:

    * `"old"`: today's hub path only (also whenever the hub has no records store in its cfg).
    * `"shadow"`: the hub path decides, answers and wakes; the records path writes the wanted record (register,
      edit, remove). The reconciler only computes: it writes the seen half (its own, independent verdict from the
      watch's end report) and compares the armed set and the end verdict with `Polianka.Records.Shadow`. No wake
      request.
    * `"new"`: the wanted record is the truth. Register, edit and remove only write it;
      `Polianka.Watches.Reconciler` arms, edits and removes the hub watch and is the one writer of the seen half
      and of the `wake` request `watch:<id>:v<version>:<state>` (data carries `effect_key`, answers G7). The watch
      only reports its end (and its wake events) to the hub (`report/6`); the hub hints the runner, which writes
      the final seen half and the wake. A watch whose record has ended is never armed again; it also expires
      at the record's deadline even with no watch process. The hub sends no wake of its own in new mode.

  Watches armed before a topic leaves old mode are adopted by the hub as `hub` records (reason `backfill`).

  The hub's cfg carries `:records_store` (nil: always old) and `:topic`. The hub runs where the watch commands
  run; the records store must be reachable from there (see lanes/J.md, cross-BEAM gap).
  """

  require Logger

  alias Polianka.Records.{Shadow, Store, Switch}
  alias Polianka.Watches.{Core, Scan, Verdict}

  @kind "watch"
  @wait_ms 15_000

  def kind, do: @kind
  def owner(topic), do: "node:" <> topic

  @doc """
  `{mode, store, topic}` for a cfg map. `ack?` (the hub, the topic's owner): acknowledge the stored mode as applied;
  a watch process reads the mode without acknowledging it.
  """
  def mode(cfg, ack? \\ true) do
    store = Map.get(cfg, :records_store)
    topic = Map.get(cfg, :topic)

    if store && is_binary(topic) do
      {safe_mode(store, topic, ack?), store, topic}
    else
      {"old", nil, topic}
    end
  end

  defp safe_mode(store, topic, ack?) do
    m = Switch.mode(store, @kind, topic)
    # the topic's node runs the stored mode from now on (c10 rule 2: the flip is applied once the owner says so)
    if ack? and not Switch.applied?(store, @kind, topic), do: Switch.applied(store, @kind, topic)
    m
  catch
    kind, reason -> Polianka.Safe.fallback(:records_safe_mode, kind, reason, "old")
  end

  @doc "Decider identity for a hub API caller: a session registering, Lili for a human, the hub otherwise."
  def writer(%{owner: o}) when is_binary(o), do: "session:" <> o
  def writer("human" <> _), do: "lili"
  def writer("lili" <> _), do: "lili"
  def writer(_), do: "hub"

  @doc "Want fields for a watch; `deadline_ms` is when the watch must have ended (max_runtime plus slack)."
  def want_fields(topic, spec, caller, deadline_ms \\ nil) do
    %{
      topic: topic,
      owner: owner(topic),
      deadline_ms: deadline_ms,
      data: %{
        "spec" => spec,
        "caller" => %{
          "owner" => caller[:owner],
          "node" => caller[:node],
          "tool_call" => caller[:tool_call]
        }
      }
    }
  end

  @doc "The caller map stored in a wanted record, back in the hub's shape."
  def caller(%{"caller" => c}, id),
    do: %{owner: c["owner"], node: c["node"] || c["owner"], tool_call: c["tool_call"], watch_id: id}

  # ---- register ----------------------------------------------------------------------------------------------

  @doc "Register through the topic's mode. `old_fun` is the hub path (`Polianka.Watches.register_now/3`)."
  def register(cfg, spec, caller, old_fun) do
    case mode(cfg) do
      {"old", _, _} -> old_fun.()
      {"shadow", store, topic} -> shadow_register(store, topic, spec, caller, {old_fun.(), cfg})
      {"new", store, topic} -> new_register(store, topic, spec, caller, cfg, old_fun)
    end
  end

  defp shadow_register(store, topic, spec, caller, {old, cfg}) do
    Shadow.run(@kind, topic, outcome(old), fn ->
      case old do
        {:ok, _text, %{"id" => id}} ->
          fields =
            want_fields(topic, Core.stringify(spec), caller, deadline(store_spec(spec, caller, cfg), now_ms(cfg)))

          {:ok, _} = Store.want(store, writer(caller), @kind, id, fields)
          %{"armed" => true}

        {:error, _} ->
          %{"armed" => false}
      end
    end)

    old
  end

  # slack past max_runtime: one sweep plus the last check
  @deadline_slack_ms 10 * 60_000

  @doc "When a watch with this normalized spec must have ended, from `now`."
  def deadline(%{"max_runtime" => r}, now) when is_number(r), do: now + round(r * 1000) + @deadline_slack_ms
  def deadline(_, _), do: nil

  defp store_spec(spec, caller, cfg),
    do: Core.normalize(Map.put(Core.stringify(spec), "owner", caller.owner), min_every: Map.get(cfg, :min_every, 15))

  defp now_ms(cfg), do: Map.get(cfg, :now, &Polianka.Watches.now_ms/0).()

  defp outcome({:ok, _, _}), do: %{"armed" => true}
  defp outcome(_), do: %{"armed" => false}

  # a record that cannot be written (store down, busy, disk) arms the old way: the hub adopts it as a backfill
  # record once the store takes writes again, so the watch is never lost to a store error. A timed-out write that
  # did land arms twice (the record's id and the hub's): two wakes, never zero
  defp new_register(store, topic, spec, caller, cfg, old_fun) do
    s = Core.normalize(Map.put(Core.stringify(spec), "owner", caller.owner), min_every: Map.get(cfg, :min_every, 15))
    id = "w_" <> Polianka.Tools.Id.ulid(now_ms(cfg))

    fields = want_fields(topic, Core.stringify(spec), caller, deadline(s, now_ms(cfg)))

    case safe_want(store, writer(caller), id, fields) do
      {:ok, _} ->
        await_armed(store, id, s, Map.get(cfg, :records_wait_ms, @wait_ms))

      {:error, e} ->
        Logger.warning("watches #{topic}: watch record not written (#{inspect(e, limit: 5)}), armed by the hub path")
        old_fun.()
    end
  rescue
    e in ArgumentError -> {:error, e.message}
  end

  defp safe_want(store, writer, id, fields) do
    Store.want(store, writer, @kind, id, fields)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp await_armed(store, id, s, wait_ms) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    poll(store, id, s, deadline)
  end

  defp poll(store, id, s, deadline) do
    pair = Store.pair(store, @kind, id)

    cond do
      Store.caught_up?(pair) and pair.seen.state == "error" ->
        {:error, pair.seen.reason}

      Store.caught_up?(pair) ->
        armed = pair.seen.data["armed"] || %{"id" => id, "name" => s["name"]}
        {:ok, pair.seen.data["text"] || ~s(Watch #{id} "#{s["name"]}" armed.), armed}

      System.monotonic_time(:millisecond) >= deadline ->
        {:ok, ~s(Watch #{id} "#{s["name"]}" recorded; the hub arms it shortly, records mode.),
         %{"id" => id, "name" => s["name"], "pending" => true, "warnings" => []}}

      true ->
        Process.sleep(100)
        poll(store, id, s, deadline)
    end
  end

  # ---- remove / edit -----------------------------------------------------------------------------------------

  @doc "Remove a watch through the topic's mode (`id` is the hub id when known)."
  def unregister(cfg, id, reason, by, old_fun) do
    case mode(cfg) do
      {"old", _, _} ->
        old_fun.()

      {"shadow", store, topic} ->
        old = old_fun.()
        Shadow.run(@kind, topic, ok?(old), fn -> ok?(end_record(store, id, reason, by)) end)
        old

      {"new", store, _topic} ->
        case end_record(store, id, reason, by) do
          {:ok, _} -> :ok
          {:error, {_, :not_found}} -> old_fun.()
          {:error, e} -> {:error, "watch record not ended: #{inspect(e)}"}
        end
    end
  end

  defp end_record(_store, nil, _reason, _by), do: {:error, {0, :not_found}}
  defp end_record(store, id, reason, by), do: Store.finish(store, writer(by), @kind, id, reason)

  @doc "Edit a watch through the topic's mode: the wanted spec becomes the old spec merged with `changes`."
  def edit(cfg, id, changes, by, old_fun) do
    case mode(cfg) do
      {"old", _, _} ->
        old_fun.()

      {"shadow", store, topic} ->
        old = old_fun.()
        Shadow.run(@kind, topic, ok?(old), fn -> ok?(edit_record(store, id, changes, by, cfg)) end)
        old

      {"new", store, _topic} ->
        case edit_record(store, id, changes, by, cfg) do
          {:ok, _} -> :ok
          {:error, :not_found} -> old_fun.()
          {:error, e} -> {:error, if(is_binary(e), do: e, else: "watch record not edited: #{inspect(e)}")}
        end
    end
  end

  defp edit_record(store, id, changes, by, cfg) do
    case id && Store.get(store, @kind, id, "wanted") do
      %{state: "active", data: %{"spec" => spec} = d, version: v} ->
        merged = Map.merge(spec, Core.stringify(changes))
        # same validation as the hub's edit: a bad change is refused before it is written
        Core.normalize(Map.put(merged, "owner", get_in(d, ["caller", "owner"])),
          min_every: Map.get(cfg, :min_every, 15)
        )

        Store.want(store, writer(by), @kind, id, %{
          data: Map.merge(d, %{"spec" => merged, "patch" => Core.stringify(changes)}),
          expect: v
        })

      _ ->
        {:error, :not_found}
    end
  rescue
    e in ArgumentError -> {:error, e.message}
  end

  defp ok?({:error, _}), do: %{"ok" => false}
  defp ok?(_), do: %{"ok" => true}

  # ---- end of a watch and wake events (reported by the watch, written by the reconciler) ----------------------

  @doc "The topic's watch mode for a hub cfg (`\"old\"` when the hub has no records store)."
  def watch_mode(cfg) do
    {m, _, _} = mode(cfg, false)
    m
  end

  @doc """
  What a watch reports to its hub (shadow and new mode) when it ends (`kind` `\"end\"`) or raises a wake event in new
  mode (`\"event\"`). The hub keeps it and hints the reconciler, which writes the seen half and the wake request:
  the runner is the only writer of the seen half (c11, c14). `r` is the last check result (nil for an expiry).
  """
  def report(kind, w, state, reason, r, %{wake?: wake?, at: t, digest: d}) do
    %{
      "kind" => kind,
      "state" => state,
      "reason" => reason || state,
      "wake" => wake?,
      "at" => t,
      "owner" => w["owner"],
      "name" => w["name"],
      "note" => get_in(w, ["spec", "wake"]),
      "digest" => d && Core.truncate(d, 2000),
      "checks" => get_in(w, ["checks", "count"]),
      "excerpt" => get_in(w, ["checks", "last_excerpt"]),
      "out" => r && tail(Map.get(r, :stdout), 4000),
      "outputs" => Verdict.want(w["spec"] || %{}),
      "typed" => get_in(w, ["spec", "verdict"]),
      # hub memory only (never written): the old path's wake for a report handed back by a flip out of new mode
      "w" => w
    }
  end

  defp tail(s, n) when is_binary(s) do
    s = if byte_size(s) > n, do: binary_part(s, byte_size(s) - n, n), else: s
    if String.valid?(s), do: s, else: nil
  end

  defp tail(_, _), do: nil

  @doc "The seen data of an ended watch, from its end report (monitor fields: verdict, typed, out, outputs)."
  def end_data(rep, verdict, wake?) do
    rep
    |> Map.take(["checks", "excerpt", "out", "outputs", "typed"])
    |> Map.merge(%{"ended" => true, "verdict" => verdict, "wake" => wake?})
  end

  @doc """
  The records path's own verdict for an end report, independent of the watch's (shadow compare, c11 rule 1): a typed
  job watch from its last check output; any other watch that says done fails when its output holds a failure marker.
  """
  def records_verdict(%{"state" => s} = rep) when s in ["done", "failed", "unmatched"] do
    if rep["typed"] == "job" and is_binary(rep["out"]) do
      case Verdict.decide(Verdict.parse(rep["out"]), rep["outputs"] || 0) do
        :done -> "done"
        {:failed, _} -> "failed"
        _ -> "unmatched"
      end
    else
      if s == "done" and is_binary(rep["out"]) and Regex.match?(Scan.marker_regex(Scan.default_markers()), rep["out"]),
        do: "failed",
        else: s
    end
  end

  def records_verdict(%{"state" => s}), do: s

  @doc "Wake request for a watch outcome: id `watch:<id>:v<version>:<state>` (once per version and verdict)."
  def wake_id(id, version, state), do: "watch:#{id}:v#{version}:#{state}"

  @doc """
  Write the D2 `wake` request `wid` for a watch report (idempotent: the same writer and id write nothing new).
  `writer` is the topic node (the reconciler's identity).
  """
  def request_wake(store, topic, wid, id, rep) do
    me = owner(topic)

    Store.request(store, me, "wake", wid, %{
      topic: topic,
      owner: me,
      parent: nil,
      data: %{
        "effect_key" => wid,
        "session" => rep["owner"],
        "watch" => id,
        "name" => rep["name"],
        "verdict" => rep["state"],
        "line" => "watch #{rep["name"]}: #{rep["state"]} — #{rep["reason"]}",
        "text" => rep["digest"],
        "wake" => rep["note"]
      }
    })
  end
end
