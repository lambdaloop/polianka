defmodule Polianka.Watches.Reconciler do
  @moduledoc """
  Owner of the `watch` kind (spec c11, c14): the runner of this reconciler is the only writer of the watch seen half
  and of watch wake requests. Watches report to their hub (`Polianka.Watches.Hub.RecordsLink`); the hub hints the
  runner; a pass reads the reports and writes.

  A pass makes the topic's watch hub match the wanted records:

    * the watch reported its end: one D2 `wake` request (id `watch:<id>:v<version>:<verdict>`, when the verdict is
      in `wake_on`), then seen with the final verdict (`ended: true`). A watch whose end was recorded is never
      re-armed, whatever the wanted version.
    * past the record's `deadline_ms` and not ended (c11 rule 2): stop the hub watch if there is one and write
      seen `expired` plus one wake, also when the process is missing or its check always errors.
    * a non-final wake event (stalled, idle, error, near_limit): one wake request per event.
    * wanted active, no hub watch with that id: arm it (same path as the tool) with the record's id; wanted
      active at a newer version than seen: apply the decider's patch; wanted ending: remove, seen `gone`.

  `state` (runners entry): `:store`, optional `:hub_for` (topic -> hub, default `Polianka.Edge.Runtime.Hosts`),
  `:now` (ms clock) and `:no_watch_rules` (ablation: no deadline rule). Without a store the reconciler does nothing.
  """

  use Polianka.Records.Reconciler
  require Logger

  alias Polianka.Records.Reconciler
  alias Polianka.Watches
  alias Polianka.Watches.Records

  @doc "Runner state for the runners entry: the runner's own store (from the runner context map)."
  def state(%{store: store}), do: %{store: store}
  def state(store), do: %{store: store}

  @impl true
  def fetch({_kind, id}, _state), do: {:ok, id}

  @impl true
  def reconcile(%{wanted: nil}, _actual, _state), do: :unchanged

  def reconcile(%{wanted: w, seen: seen}, _actual, state) do
    if state_get(state, :store), do: records(hub(state, w.topic), w, seen, state), else: :unchanged
  end

  defp records(hub, w, seen, state) do
    if hub, do: GenServer.cast(hub, {:records_runner, runner_pid()})
    open? = w.state != "ending"

    cond do
      # an end once recorded stays: never re-armed (the wake request was written before this seen)
      open? and flag?(seen, "ended") ->
        if hub, do: GenServer.cast(hub, {:records_ack, w.id, :all})
        {:seen, seen.state, seen.reason, seen.data}

      # a record an earlier rollback handed back: its hub watch either still runs (taken over) or ended (and woke)
      open? and flag?(seen, "handed_back") and hub != nil ->
        if lookup(hub, w.id),
          do: {:seen, "ok", "matches", %{}},
          else: {:seen, "ended", "ended on the old path", %{"ended" => true, "verdict" => "old_path", "wake" => false}}

      true ->
        live(hub, w, seen, state)
    end
  end

  defp flag?(nil, _), do: false
  defp flag?(seen, k), do: seen.data[k] == true

  # the ack of an end report waits for the seen write: a lost write leaves the report for the next pass
  @impl true
  def finish(item, result, ctx) do
    res = Reconciler.write_result(item, result, ctx)

    case {res, Process.delete(:watch_records_ack)} do
      {{:ok, _}, {hub, id, what}} -> GenServer.cast(hub, {:records_ack, id, what})
      _ -> :ok
    end

    res
  end

  defp live(hub, w, seen, state) do
    # look up before reading the reports: a watch reports its end before the hub forgets it
    pid = hub && lookup(hub, w.id)
    reps = (hub && reports(hub, w.id)) || []
    store = state_get(state, :store)

    cond do
      w.state == "ending" and hub == nil ->
        {:error, "no watch hub for topic #{w.topic} here"}

      w.state == "ending" ->
        remove(hub, pid, w, seen)

      rep = Enum.find(reps, &(&1["kind"] == "end")) ->
        ended(store, hub, w, rep)

      past_deadline?(w, state) ->
        expire(store, hub, pid, w)

      hub == nil ->
        {:error, "no watch hub for topic #{w.topic} here"}

      true ->
        events(store, hub, w, reps)
        arm(store, hub, pid, w, seen)
    end
  end

  defp arm(store, hub, pid, w, seen) do
    r = act(hub, pid, w, seen)
    # the watch can end while the pass arms it (a first check that already matches)
    case Enum.find(reports(hub, w.id), &(&1["kind"] == "end")) do
      nil -> r
      rep -> ended(store, hub, w, rep)
    end
  end

  defp ended(store, hub, w, rep) do
    state = rep["state"]
    # a report a watch raised before the switch retired (`"mode"` old or shadow) already woke the old way
    wake? = rep["wake"] == true and rep["mode"] in ["new", nil]
    if wake?, do: wake!(store, w, Records.wake_id(w.id, w.version, state), rep)
    if wake? and state == "expired", do: timed_out(hub, w, rep)
    Process.put(:watch_records_ack, {hub, w.id, :all})
    {:seen, state, rep["reason"], Records.end_data(rep, state, wake?)}
  end

  defp expire(store, hub, pid, w) do
    if pid, do: Watches.unregister_now(hub, w.id, "expired: past its deadline", "records")
    spec = w.data["spec"] || %{}
    why = "past its deadline (#{DateTime.from_unix!(w.deadline_ms, :millisecond)}) and not ended"

    rep = %{
      "state" => "expired",
      "reason" => why,
      "owner" => get_in(w.data, ["caller", "owner"]),
      "name" => spec["name"],
      "note" => spec["wake"],
      "digest" =>
        "timed out, condition not met: the watch did not end by its deadline#{if pid, do: "; stopped", else: "; no watch process"}"
    }

    wake!(store, w, Records.wake_id(w.id, w.version, "expired"), rep)
    timed_out(hub, w, rep)
    if hub, do: Process.put(:watch_records_ack, {hub, w.id, :all})
    {:seen, "expired", why, Records.end_data(rep, "expired", true)}
  end

  # a timed-out watch also reaches the topic's manager (it wakes it: "timed out" is a needs-the-manager line), so a
  # session that cannot be woken, or does not act, is not left asleep unseen
  defp timed_out(nil, _w, _rep), do: :ok

  defp timed_out(hub, w, rep) do
    owner = rep["owner"]

    with f when is_function(f, 2) <- Watches.cfg(hub)[:manager_line], true <- is_binary(owner) do
      name = (Watches.cfg(hub)[:owner_name] || (&Function.identity/1)).(owner)

      f.(
        owner,
        "[polianka] watch #{rep["name"] || w.id} of #{name} timed out, condition not met (#{rep["reason"]}). " <>
          "The session was woken; if it does not act, nudge it."
      )
    end

    :ok
  rescue
    e ->
      Logger.warning("watch timed-out manager line failed: #{inspect(e)}")
      :ok
  end

  defp events(store, hub, w, reps) do
    evs = Enum.filter(reps, &(&1["kind"] == "event"))

    for e <- evs,
        e["mode"] in ["new", nil],
        do: wake!(store, w, Records.wake_id(w.id, w.version, "#{e["state"]}@#{e["at"]}"), e)

    if evs != [], do: GenServer.cast(hub, {:records_ack, w.id, {:events, Enum.map(evs, & &1["at"])}})
  end

  defp wake!(store, w, wid, rep) do
    case Records.request_wake(store, w.topic, wid, w.id, rep) do
      {:ok, _} -> :ok
      # an earlier pass wrote it (same writer, same id): one wake
      {:error, {_, :id_taken}} -> :ok
      err -> exit({:wake_request_failed, err})
    end
  end

  defp past_deadline?(w, state) do
    !state_get(state, :no_watch_rules) and is_integer(w.deadline_ms) and now(state) > w.deadline_ms
  end

  defp remove(hub, pid, w, seen) do
    if pid, do: Watches.unregister_now(hub, w.id, w.reason || "ended", "records")
    if hub, do: Process.put(:watch_records_ack, {hub, w.id, :all})
    {:seen, "gone", "removed: #{w.reason || "ended"}", Map.merge((seen && seen.data) || %{}, %{"armed" => nil})}
  end

  defp act(hub, nil, w, _seen), do: arm(hub, w)
  # only an ok seen at this version means applied: a crash error at the same version is retried
  defp act(_hub, _pid, w, seen) when seen != nil and seen.seen_version == w.version and seen.state == "ok",
    do: :unchanged

  defp act(hub, _pid, w, _seen), do: edit(hub, w)

  defp arm(hub, w) do
    case Watches.register_now(hub, w.data["spec"], Records.caller(w.data, w.id)) do
      {:ok, text, details} -> {:ok, "armed", %{"armed" => details, "text" => text}}
      {:error, why} -> {:error, why}
    end
  end

  # the decider stores the change it made next to the merged spec (`Records.edit/5`): apply that change
  defp edit(hub, w) do
    case w.data["patch"] do
      p when is_map(p) and map_size(p) > 0 ->
        case Watches.edit_now(hub, w.id, p, "records") do
          {:error, why} -> {:error, to_string(why)}
          _ -> {:ok, "edited", %{"changed" => Enum.sort(Map.keys(p))}}
        end

      _ ->
        {:ok, "matches"}
    end
  end

  # ---- helpers ------------------------------------------------------------------------------------------------

  defp reports(hub, id) do
    GenServer.call(hub, {:records_reports, id}, 5_000)
  catch
    :exit, _ -> []
  end

  defp lookup(hub, id) do
    GenServer.call(hub, {:lookup, id}, 5_000)
  catch
    :exit, _ -> nil
  end

  # the pass runs in a process the runner spawn-links: its one link is the runner (the hint target)
  defp runner_pid do
    case Process.info(self(), :links) do
      {:links, [p | _]} when is_pid(p) -> p
      _ -> nil
    end
  end

  defp now(state) do
    case state_get(state, :now) do
      f when is_function(f, 0) -> f.()
      _ -> System.system_time(:millisecond)
    end
  end

  defp hub(state, topic) do
    case state_get(state, :hub_for) do
      f when is_function(f, 1) -> f.(topic)
      _ -> default_hub(topic)
    end
  end

  defp default_hub(topic) do
    hosts = Polianka.Edge.Runtime.Hosts
    if Code.ensure_loaded?(hosts) and function_exported?(hosts, :watches, 1), do: hosts.watches(topic)
  end

  defp state_get(state, k) when is_map(state), do: Map.get(state, k)
  defp state_get(state, k) when is_list(state), do: Keyword.get(state, k)
  defp state_get(_, _), do: nil
end
