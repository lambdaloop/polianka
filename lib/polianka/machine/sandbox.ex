defmodule Polianka.Machine.Sandbox do
  @moduledoc """
  Reconciler of the `sandbox` kind (records lane A, issues 8 and 10): one topic node (sandbox) on this machine.
  Wanted `sandbox` id `<topic>`, owner `machine:<host>`, data `%{"state" => "running" | "stopped"}`; deciders are
  lili, the hub and the machine itself. The machine store is its home, so it works with the hub gone.

  Rules (recs.qnt `canStart`, `canStop`, `canClearExpect`, BAD_BUILD):

    * start only while running is wanted, a TUI holds the topic's lease (StartOnlyLeased) and no node answers;
    * an expectation (`"expect"` in the seen data, written before the start) stops a second start while one is in
      flight (SingleDaemon); a stale expectation (the start was lost, e.g. the agent died mid-start) is cleared
      without counting, and the next pass may start again (the model's spawn_lost then clearExpect);
    * failed starts are counted in the seen data with the release they ran on; at `qmax` (2) the sandbox is
      quarantined: seen `"error"`, `"quarantined" => true`, reason with the exit code and output tail
      (CrashLoopBounded). A new release resets the count (QuarantineCleared);
    * stop only when stop is wanted (or the record is ending) and no session is busy (NoKillMidTool).

  Switch `sandbox:<topic>`: `"old"` does nothing (bin/polianka-node ensure starts nodes), `"shadow"` compares whether
  a node is up with whether records want one, `"new"` acts.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Machine.Steps
  alias Polianka.Records.{Shadow, Store, Switch}

  @kind "sandbox"
  @qmax 2
  @expect_ms 90_000
  @handed_back "handed back to the old path"

  def kind, do: @kind

  @impl true
  def fetch({@kind, topic}, st) do
    m = Steps.mod(st)
    # Counts belong to the release the machine runs: they reset once it follows a new one.
    Steps.read(fn -> Map.put(m.status(st, topic), :release, m.running(st)) end)
  end

  @impl true
  def reconcile(%{wanted: nil}, _actual, _st), do: :unchanged
  # A failed read is transient: keep the counts and the expectation (an error seen would wipe them), look again.
  def reconcile(%{seen: s}, {:error, why}, _st), do: {:pending, "cannot read the node: #{why}", (s && s.data) || %{}}

  def reconcile(%{wanted: w} = pair, {:ok, actual}, st) do
    case Switch.mode(st.store, @kind, w.id) do
      "old" -> hand_back(pair)
      "shadow" -> shadow(w, actual)
      "new" -> act(pair, actual, st)
    end
  end

  @doc """
  Rollback (switch back to `old`, or `config :records_rollback`): an open start or stop is handed back once, as seen
  pending `"handed back to the old path"` with the counts kept and the expectation dropped (the old path,
  `bin/polianka-node ensure`, may start the node itself; that start is not this path's failure). Then nothing more
  is written or run until the switch says `new` again.
  """
  def hand_back(%{seen: %{state: "pending", reason: r} = s}) when r != @handed_back,
    do: {:pending, @handed_back, Map.drop(s.data || %{}, ["expect", "started"])}

  def hand_back(_pair), do: :unchanged

  @impl true
  def finish(_item, :unchanged, _ctx), do: {:ok, :unchanged}
  def finish(item, result, ctx), do: Polianka.Records.Reconciler.write_result(item, result, ctx)

  defp shadow(w, actual) do
    Shadow.compare(@kind, w.id, %{"up" => actual.up}, %{"up" => run?(w) and actual.lease},
      explain: fn _ -> if actual.busy, do: "session busy" end
    )

    :unchanged
  end

  defp act(%{wanted: w, seen: s}, a, st) do
    data = counts((s && s.data) || %{}, a.release)
    if run?(w), do: run(w, s, a, data, st), else: halt(w, a, data, st)
  end

  defp halt(w, a, data, st) do
    gone = if w.state == "ending", do: "gone", else: "stopped"
    data = Map.delete(data, "expect")

    cond do
      not a.up -> {:seen, gone, "no node running", data}
      a.busy -> {:pending, "stop wanted, waiting for the session to go idle", data}
      true -> stopped(Steps.mod(st).stop(st, w.id), gone, data)
    end
  end

  defp stopped(:ok, gone, data), do: {:seen, gone, "stopped", data}
  defp stopped({:error, why}, _gone, data), do: {:pending, "stop failed: #{why}, will retry", data}

  defp run(w, s, a, data, st) do
    qmax = Map.get(st, :qmax, @qmax)
    expect = data["expect"]

    cond do
      a.up ->
        {:ok, "running",
         data |> Map.drop(["expect", "started"]) |> Map.merge(%{"fail_starts" => 0, "quarantined" => false})}

      data["fail_starts"] >= qmax ->
        quarantined(data)

      # Started fine but no node answers now, before one was ever seen up: a crash after boot counts too.
      data["started"] ->
        failed(Map.delete(data, "started"), "node exited after start", qmax)

      expect && now() - expect < Map.get(st, :expect_ms, @expect_ms) ->
        {:pending, "start in flight", data}

      # The start was lost (no node came up, nothing reported a failure): clear it, start again next pass.
      # Starts that fail or time out are counted by start/5; a start that crashes the agent each time is
      # bounded by the runner's crash quarantine.
      expect ->
        {:pending, "start lost, no node came up; will start again", Map.delete(data, "expect")}

      not a.lease ->
        {:pending, "running wanted, waiting for a TUI lease", data}

      # A stale item (seen moved since it was read, e.g. an expectation written by a pass this one did not see):
      # never start from it, the write that moved seen brings a fresh pass.
      stale?(w, s, st) ->
        :unchanged

      true ->
        start(w, s, data, st, qmax)
    end
  end

  # The expectation is stored before the start, so a crash mid-start never leads to a second start.
  defp start(w, s, data, st, qmax) do
    expect = Map.put(data, "expect", now())

    seen = %{seen_version: (s && s.seen_version) || 0, state: "pending", reason: "starting", data: expect}

    # No stored expectation, no start: a crash after an unrecorded start could start a second node.
    with {:ok, _} <- Store.see(st.store, st.owner, @kind, w.id, seen),
         :ok <- Steps.mod(st).start(st, w.id) do
      {:ok, "started", Map.put(data, "started", now())}
    else
      {:error, code, why} -> failed(data, "start failed (exit #{code}): #{why}", qmax)
      {:error, why} -> {:pending, "not started, expectation not stored: #{inspect(why)}", data}
    end
  end

  defp failed(data, why, qmax) do
    data = Map.merge(data, %{"fail_starts" => data["fail_starts"] + 1, "last_failure" => why})
    if data["fail_starts"] >= qmax, do: quarantined(data), else: {:pending, why <> ", will retry", data}
  end

  defp quarantined(data) do
    data = Map.put(data, "quarantined", true)
    {:seen, "error", "quarantined after #{data["fail_starts"]} failed starts: #{data["last_failure"]}", data}
  end

  # Failure counts belong to the release they happened on: a new release starts from zero (QuarantineCleared).
  defp counts(data, release) do
    if data["release"] == release,
      do: Map.put_new(data, "fail_starts", 0),
      else:
        data
        |> Map.drop(["expect", "last_failure"])
        |> Map.merge(%{"release" => release, "fail_starts" => 0, "quarantined" => false})
  end

  defp stale?(w, s, st) do
    now = Store.get(st.store, @kind, w.id, "seen")
    (now && now.seq) != (s && s.seq)
  end

  defp run?(w), do: w.state != "ending" and (w.data || %{})["state"] != "stopped"
  defp now, do: System.system_time(:millisecond)
end
