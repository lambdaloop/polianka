defmodule Polianka.Machine.Backfill do
  @moduledoc """
  Migration step c13 for lane A: when the machine agent starts, write what the old path already runs as records
  under the ids the new path uses, so the first shadow pass has a seen half to compare and a flip to `new` starts
  from the real state instead of starting nodes again.

    * `release` (id host): when the hub's wanted record is here and has no seen half yet, seen
      `"backfill: running <v>"` with data `version`. Caught up only when the wanted version is the one running.
    * `sandbox` (id topic): for every topic node that is up and has no seen half, a wanted `running` (the machine is
      a decider of sandbox) when none exists, and seen `ok "backfill: node running"` with zero failure counts.

  It never overwrites a seen half, so a restart of the agent changes nothing. Runs once, before the runners start
  (a child that returns `:ignore`).
  """

  require Logger

  alias Polianka.Machine.Steps
  alias Polianka.Records.Store

  def child_spec(st), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [st]}, restart: :temporary}

  def start_link(st) do
    run(st)
    :ignore
  end

  @doc "Backfill; returns the ids written as `[{kind, id}]`."
  def run(st) do
    m = Steps.mod(st)
    running = safe(fn -> m.running(st) end)
    rel = release(st, running)
    boxes = for t <- safe(fn -> m.topics(st) end) || [], up?(m, st, t), sandbox(st, t, running), do: {"sandbox", t}
    rel ++ boxes
  end

  defp release(_st, nil), do: []

  defp release(st, v) do
    case Store.pair(st.store, "release", st.host) do
      %{wanted: %{owner: owner} = w, seen: nil} when owner == st.owner ->
        sv = if Map.get(w.data || %{}, "version") == v, do: w.version, else: 0

        ok =
          see(st, "release", st.host, %{
            seen_version: sv,
            state: "ok",
            reason: "backfill: running #{v}",
            data: %{"version" => v}
          })

        if ok, do: [{"release", st.host}], else: []

      _ ->
        []
    end
  end

  defp sandbox(st, topic, release) do
    case Store.pair(st.store, "sandbox", topic) do
      %{seen: nil, wanted: w} ->
        w = w || want(st, topic)
        data = %{"release" => release, "fail_starts" => 0, "quarantined" => false}
        sv = if (w && (w.data || %{})["state"] != "stopped") and w.state != "ending", do: w.version, else: 0

        w != nil and
          see(st, "sandbox", topic, %{seen_version: sv, state: "ok", reason: "backfill: node running", data: data})

      _ ->
        false
    end
  end

  defp want(st, topic) do
    fields = %{topic: topic, owner: st.owner, data: %{"state" => "running"}, reason: "backfill: node running"}

    case Store.want(st.store, st.owner, "sandbox", topic, fields) do
      {:ok, %{} = w} -> w
      other -> log(topic, other, nil)
    end
  end

  defp see(st, kind, id, fields) do
    case Store.see(st.store, st.owner, kind, id, fields) do
      {:ok, _} -> true
      other -> log("#{kind}:#{id}", other, false)
    end
  end

  defp up?(m, st, t), do: (safe(fn -> m.status(st, t) end) || %{up: false}).up

  defp safe(f) do
    f.()
  rescue
    e -> log("read", e, nil)
  end

  defp log(what, why, result) do
    Logger.warning("machine backfill #{what}: #{inspect(why)}")
    result
  end
end
