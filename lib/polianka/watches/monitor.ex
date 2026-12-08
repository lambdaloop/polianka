defmodule Polianka.Watches.Monitor do
  @moduledoc """
  Runtime checks of the watch properties over a records store (c11, recs.qnt). Each returns the violating
  records, `[]` when the property holds.

  - `no_false_done/1` (NoFalseDone): a typed job watch says `done` only when its last check, re-read from the
    record, shows every job finished with exit 0 and every output present with no failure marker.
  - `watch_resolves/2` (WatchResolves): a wanted watch past its deadline has an end state on its seen half (or was
    handed back to the old path by a rollback).
  """

  alias Polianka.Records.Store
  alias Polianka.Watches.Verdict

  @kind "watch"

  @doc "Typed job watches whose `done` is not backed by their last check output."
  def no_false_done(store) do
    for %{state: "done", data: %{"typed" => "job"} = d} = r <- Store.list(store, kind: @kind, half: "seen"),
        (why = false_done(d)) != nil do
      %{id: r.id, topic: r.topic, why: why}
    end
  end

  @doc "Why the seen data `d` of a done typed job watch is not backed by its last check, or nil (NoFalseDone)."
  def false_done(%{"typed" => "job"} = d) do
    case Verdict.decide(Verdict.parse(d["out"] || ""), d["outputs"] || 0) do
      :done -> nil
      other -> "said done but the last check reads #{inspect(other)}"
    end
  end

  def false_done(_d), do: nil

  @doc "Active wanted watches past their deadline (ms, same clock as the records) with no end state seen."
  def watch_resolves(store, now) do
    seen = Map.new(Store.list(store, kind: @kind, half: "seen"), &{&1.id, &1})

    for %{state: "active", deadline_ms: dl} = r <- Store.list(store, kind: @kind, half: "wanted"),
        is_integer(dl) and now > dl,
        not ended?(seen[r.id]) do
      %{id: r.id, topic: r.topic, why: "past its deadline with no end state"}
    end
  end

  @doc "True when a watch's seen half shows an end state."
  def ended?(%{data: %{"ended" => true}}), do: true
  # handed back to the old path by a rollback: the old path owns its end
  def ended?(%{data: %{"handed_back" => true}}), do: true
  def ended?(%{state: "gone"}), do: true
  def ended?(_), do: false
end
