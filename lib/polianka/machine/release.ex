defmodule Polianka.Machine.Release do
  @moduledoc """
  Reconciler of the `release` kind on one machine (records lane A, issue 4). The hub (or lili) wants a release per
  host: wanted `release` id `<host>`, owner `machine:<host>`, data `%{"version" => v, "source" => dir}`. This
  machine's agent pulls it from its own store and walks a stored step machine (spec c10 rule 10, c13, c15):

      install (skipped when on disk) -> trial (boot v, read one record of each kind) -> commit (switch current)
        -> follow (restart onto v at a tool boundary) -> seen "ok" with the running version

  Wanted kinds cannot `advance`, so the step lives in the pending seen data (`%{"target", "step", "at_ms"}`): a
  pass resumes from it and never runs a step twice (OneInstallEach). Nothing is refused while the hub or a node is
  booting: the record waits in the store (NoBootRefusal). Failure of install or trial is seen `"error"` with the
  reason and leaves `current` alone (roll back = keep the old release). Release actions run in the machine agent,
  never inside a topic sandbox (`bin/polianka-release` refuses `POLIANKA_ROLE=topic`).

  Switch `release:<host>`: `"old"` does nothing (the old deploy/hot-reload path works); `"shadow"` acts on nothing
  and compares the release the old path left current with the wanted one; `"new"` runs the step machine.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Machine.Steps
  alias Polianka.Records.{Shadow, Switch}

  @kind "release"
  @follow_retry_ms 120_000
  @follow_max 3
  @handed_back "handed back to the old path"
  @shadow_grace_ms 120_000

  def kind, do: @kind

  @impl true
  def keys(st), do: [{@kind, st.host}]

  @impl true
  def fetch({@kind, _id}, st) do
    m = Steps.mod(st)
    Steps.read(fn -> %{current: m.current(st), running: m.running(st)} end)
  end

  @impl true
  def reconcile(%{wanted: nil}, _actual, _st), do: :unchanged

  # A failed read is transient: keep the seen record as it is (step note included) and look again.
  def reconcile(%{seen: s}, {:error, why}, _st), do: {:pending, "cannot read releases: #{why}", (s && s.data) || %{}}

  def reconcile(%{wanted: w} = pair, {:ok, actual}, st) do
    case Switch.mode(st.store, @kind, st.host) do
      "old" -> hand_back(pair)
      "shadow" -> shadow(w, actual, st)
      "new" when w.state == "ending" -> {:seen, "gone", "release no longer wanted", %{}}
      "new" -> step(pair, actual, st)
    end
  end

  # Old and shadow modes write nothing: :unchanged must not become seen "ok unchanged".
  @impl true
  def finish(_item, :unchanged, _ctx), do: {:ok, :unchanged}
  def finish(item, result, ctx), do: Polianka.Records.Reconciler.write_result(item, result, ctx)

  defp shadow(w, actual, st) do
    grace = Map.get(st, :shadow_grace_ms, @shadow_grace_ms)
    young? = now() - (w.updated_ms || 0) < grace

    Shadow.compare(@kind, st.host, %{"current" => actual.current}, %{"current" => version(w)},
      explain: fn _ -> if young?, do: "rollout in progress" end
    )

    :unchanged
  end

  defp step(%{wanted: w, seen: s}, actual, st) do
    v = version(w)

    cond do
      not is_binary(v) or v == "" -> {:error, "wanted release names no version"}
      # A failed step is final for this wanted version (no retry loop); the decider re-wants to try again.
      s && s.seen_version == w.version && s.state == "error" -> :unchanged
      actual.current == v and actual.running == v -> {:ok, "running #{v}", %{"version" => v}}
      true -> next_step(w, v, note(s, v), actual, st)
    end
  end

  @doc """
  Rollback (switch back to `old`, or `config :records_rollback`): a step the records path left open is handed back
  once, as seen pending `"handed back to the old path"` with its step note kept; then nothing more is written or
  run (the old deploy/hot-reload path does the work). Flipping to `new` again resumes from the note, so a release
  the old path already installed or committed is not done twice (`installed?` and `current` are read first).
  """
  def hand_back(%{seen: %{state: "pending", reason: r} = s}) when r != @handed_back,
    do: {:pending, @handed_back, s.data || %{}}

  def hand_back(_pair), do: :unchanged

  defp note(s, v), do: if(s && s.state == "pending" && s.data["target"] == v, do: s.data, else: %{})

  defp next_step(w, v, note, actual, st) do
    m = Steps.mod(st)

    cond do
      actual.current == v ->
        follow(m, st, v, note, actual)

      not m.installed?(st, v) ->
        then_(m.install(st, v, w.data || %{}), "install #{v} failed", fn ->
          pending(v, "installed", "installed #{v}")
        end)

      note["step"] != "trialed" ->
        then_(m.trial(st, v), "trial of #{v} failed, kept #{actual.current}", fn ->
          pending(v, "trialed", "trial of #{v} passed")
        end)

      true ->
        then_(m.commit(st, v), "commit #{v} failed", fn -> pending(v, "committed", "committed #{v}") end)
    end
  end

  # current is v, the BEAM still runs another release: restart at a tool boundary (no live session on any topic
  # node of this machine, recs.qnt canFollow), once per retry window, at most `follow_max` times.
  defp follow(m, st, v, note, actual) do
    follows = note["follows"] || 0
    max = Map.get(st, :follow_max, @follow_max)

    cond do
      note["step"] == "follow" and now() - (note["at_ms"] || 0) < Map.get(st, :follow_retry_ms, @follow_retry_ms) ->
        {:pending, "restarting onto #{v}", note}

      follows >= max ->
        {:error, "follow #{v} did not take after #{follows} restarts (running #{actual.running || "unknown"})"}

      Steps.busy?(m, st) ->
        # keep the restart count: a busy edge between restarts must not reset the bound
        waiting = if note["step"] == "committed", do: note, else: note(v, "committed", follows)
        {:pending, "#{v} committed, waiting for a tool boundary", waiting}

      true ->
        restart(m.follow(st, v), v, follows)
    end
  end

  defp restart(:ok, v, _follows), do: {:ok, "running #{v}", %{"version" => v}}

  defp restart(:busy, v, follows),
    do: {:pending, "#{v} committed, waiting for a tool boundary", note(v, "committed", follows)}

  defp restart(:restarting, v, follows), do: {:pending, "restarting onto #{v}", note(v, "follow", follows + 1)}
  defp restart({:error, why}, v, _follows), do: {:error, "follow #{v} failed: #{why}"}

  defp note(v, step, follows), do: %{"target" => v, "step" => step, "at_ms" => now(), "follows" => follows}

  # Keep the note (and its time) while the step does not move, so a waiting pass rewrites nothing.
  defp pending(v, step, reason, note \\ %{})
  defp pending(_v, step, reason, %{"step" => step} = note), do: {:pending, reason, note}
  defp pending(v, step, reason, _note), do: {:pending, reason, %{"target" => v, "step" => step, "at_ms" => now()}}

  defp then_(:ok, _what, next), do: next.()
  defp then_({:error, why}, what, _next), do: {:error, "#{what}: #{why}"}

  defp version(w), do: (w.data || %{})["version"]
  defp now, do: System.system_time(:millisecond)
end
