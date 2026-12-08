defmodule Polianka.Watches.Records do
  @moduledoc """
  The `watch` kind on records (spec c11). The wanted record is the truth. Register, edit and remove only write it;
  `Polianka.Watches.Reconciler` arms, edits and removes the hub watch and is the one writer of the seen half and of
  the `wake` request `watch:<id>:v<version>:<state>` (data carries `effect_key`, answers G7). The watch only reports
  its end (and its wake events) to the hub (`report/6`); the hub hints the runner, which writes the final seen half
  and the wake. A watch whose record has ended is never armed again; it also expires at the record's deadline even
  with no watch process. The hub sends no wake of its own for a records watch.

  Watches armed on the hub with no wanted record are adopted by the hub as `hub` records (reason `backfill`).

  The hub's cfg carries `:records_store` and `:topic`. A hub without a records store (no store running there) arms
  and wakes on the hub alone. The hub runs where the watch commands run; the records store must be reachable from
  there (see lanes/J.md, cross-BEAM gap).
  """

  require Logger

  alias Polianka.Records.Store
  alias Polianka.Watches.{Core, Verdict}

  @kind "watch"
  @wait_ms 15_000

  def kind, do: @kind
  def owner(topic), do: "node:" <> topic

  @doc "`{store, topic}` for a hub cfg map, nil when the hub has no records store (the hub path alone)."
  def store(cfg) do
    store = Map.get(cfg, :records_store)
    topic = Map.get(cfg, :topic)
    if store && is_binary(topic), do: {store, topic}
  end

  @doc "True when the hub's watches go through records (the hub has a records store)."
  def records?(cfg), do: store(cfg) != nil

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

  @doc "Register a watch. `hub_fun` is the hub path (`Polianka.Watches.register_now/3`), used without a store."
  def register(cfg, spec, caller, hub_fun) do
    case store(cfg) do
      nil -> hub_fun.()
      {store, topic} -> new_register(store, topic, spec, caller, cfg, hub_fun)
    end
  end

  # slack past max_runtime: one sweep plus the last check
  @deadline_slack_ms 10 * 60_000

  @doc "When a watch with this normalized spec must have ended, from `now`."
  def deadline(%{"max_runtime" => r}, now) when is_number(r), do: now + round(r * 1000) + @deadline_slack_ms
  def deadline(_, _), do: nil

  defp now_ms(cfg), do: Map.get(cfg, :now, &Polianka.Watches.now_ms/0).()

  # a record that cannot be written (store down, busy, disk) arms on the hub directly: the hub adopts it as a backfill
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

  @doc "Remove a watch (`id` is the hub id when known)."
  def unregister(cfg, id, reason, by, hub_fun) do
    case store(cfg) do
      nil ->
        hub_fun.()

      {store, _topic} ->
        case end_record(store, id, reason, by) do
          {:ok, _} -> :ok
          {:error, {_, :not_found}} -> hub_fun.()
          {:error, e} -> {:error, "watch record not ended: #{inspect(e)}"}
        end
    end
  end

  defp end_record(_store, nil, _reason, _by), do: {:error, {0, :not_found}}
  defp end_record(store, id, reason, by), do: Store.finish(store, writer(by), @kind, id, reason)

  @doc "Edit a watch: the wanted spec becomes the old spec merged with `changes`."
  def edit(cfg, id, changes, by, hub_fun) do
    case store(cfg) do
      nil ->
        hub_fun.()

      {store, _topic} ->
        case edit_record(store, id, changes, by, cfg) do
          {:ok, _} -> :ok
          {:error, :not_found} -> hub_fun.()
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

  # ---- end of a watch and wake events (reported by the watch, written by the reconciler) ----------------------

  @doc """
  What a watch reports to its hub when it ends (`kind` `\"end\"`) or raises a wake event (`\"event\"`). The hub keeps it and hints the reconciler, which writes the seen half and the wake request:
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
      "typed" => get_in(w, ["spec", "verdict"])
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
