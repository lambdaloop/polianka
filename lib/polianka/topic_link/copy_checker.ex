defmodule Polianka.TopicLink.CopyChecker do
  @moduledoc """
  The hub's reconciler for `copy_check` records (lane G, spec `CopyIsPrefix`, `CopyConverges`): one wanted record
  per linked topic (id = topic, home hub, decider and owner `"hub"`), whose seen half says the hub copy of the topic
  is a prefix of the node's store (`Polianka.TopicLink.CopyCheck.check/1`).

  Seen data: `count`, `hash` (of the hub copy up to `upto`), `home_seq` (the node's head), `checked_ms`, `mode`,
  the monitor fields `extra`, `prefix`, `dups` (`Polianka.Records.Monitors` CopyFromHome, CopyIsPrefix, NoDupRows), and
  `explained`/`held` (blocks whose holes are node ids the hub holds in another topic, `CopyCheck.check/1`): each pass
  hands the last `explained` back to the check, so those blocks are compared once.

  Each pass heals a diverged copy (`Polianka.TopicLink.Hub.heal_from/3`) and fills holes: the hub pulls the
  node's rows by seq and its copy owner writes them (`Polianka.TopicLink.Hub.fill/4`, idempotent by seq). A copy
  with holes is checked again on the next pass, not after `every_ms`.

  `run_now/2` runs a topic's check now (operator, rpc).

  The sweep (`keys/1`) plants the wanted record for every linked topic and checks again after
  `every_ms` (default 10 minutes); a repair is confirmed by the next pass (`pending`).

  State (runner `:state`, defaults when nil): `store` (`Polianka.EventStore`), `hub` (`Polianka.TopicLink.Hub`),
  `every_ms`.
  """

  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.Store
  alias Polianka.TopicLink.{CopyCheck, Hub, RecordsCopy}

  @kind "copy_check"
  @every_ms 600_000

  @doc "The runner state with defaults filled in."
  def conf(nil), do: conf(%{})

  def conf(st) when is_map(st),
    do: Map.merge(%{store: Polianka.EventStore, hub: Hub, every_ms: @every_ms}, st)

  @impl true
  def keys(st) do
    st = conf(st)

    for {topic, %{up: true}} <- links(st.hub) do
      plant(st.store, topic)
      {@kind, topic}
    end
  end

  defp links(hub) do
    Hub.links(hub)
  catch
    :exit, _ -> %{}
  end

  # the hub decides a copy check exists for each linked topic: written once, never bumped
  defp plant(store, topic) do
    if is_nil(Store.get(store, @kind, topic, "wanted")),
      do: Store.want(store, "hub", @kind, topic, topic: topic, owner: "hub", data: %{})
  end

  @impl true
  def fetch({@kind, _topic}, _st), do: {:ok, nil}

  # an ended check is answered gone, never checked again (every ending wanted is answered, `Reconciler`)
  @impl true
  def reconcile(%{wanted: %{state: "ending"}}, _actual, _st), do: {:seen, "gone", "copy_check ended", %{}}

  def reconcile(%{wanted: w, seen: s}, _actual, st) do
    st = conf(st)
    if recent?(w, s, st.every_ms), do: :unchanged, else: check(w.id, st, explained(s))
  end

  # unfilled holes (a check before fills were built, or an old shadow pass) are filled now, not after `every`
  defp recent?(w, s, every) do
    s != nil and s.seen_version == w.version and s.state in ["ok", "degraded"] and
      s.data["state"] != "holes" and
      is_integer(s.data["checked_ms"]) and now() - s.data["checked_ms"] < every
  end

  defp explained(%{data: %{"explained" => e}}) when is_list(e),
    do:
      Enum.filter(e, &match?([b, h, n, k] when is_integer(b) and is_integer(k) and (is_binary(h) or is_binary(n)), &1))

  defp explained(_seen), do: []

  @doc """
  Run the copy check of `topic` now (operator, `scripts/rehearsal/rpc.sh`): the hub's records runner for
  `copy_check` is asked to run the key, past `every_ms`. `:ok`, or `{:error, :no_runner}`.
  """
  def run_now(topic, sup \\ Polianka.Core.Supervisor) when is_binary(topic) do
    with {:ok, runners} <- child(sup, {Polianka.Records.Runners, "hub"}),
         {:ok, runner} <- child(runners, {Polianka.Records.Runner, __MODULE__}) do
      send(runner, {:enqueue, {@kind, topic}})
      :ok
    end
  end

  defp child(sup, id) do
    case Enum.find(Supervisor.which_children(sup), &match?({^id, pid, _, _} when is_pid(pid), &1)) do
      {_, pid, _, _} -> {:ok, pid}
      nil -> {:error, :no_runner}
    end
  catch
    :exit, _ -> {:error, :no_runner}
  end

  defp check(topic, st, explained) do
    env = %{
      store: st.store,
      topic: topic,
      ask: &Hub.ask(st.hub, topic, &1, &2),
      heal: &Hub.heal_from(st.hub, topic, &1),
      put: &Hub.fill(st.hub, topic, &1, 30_000),
      repair: true,
      fill: true,
      explained: explained
    }

    env |> CopyCheck.check() |> result() |> with_monitor(st.store, topic) |> with_records(RecordsCopy.sync(env))
  end

  # the fields the CopyFromHome, CopyIsPrefix and NoDupRows monitors read (`Polianka.Records.Monitors`): `extra` hub
  # rows the home lacks at their seq, `prefix` false when a hub row differs from the home's (holes are a copy loss
  # being filled, not a wrong row), `dups` rows repeating a seq or id
  defp with_monitor({tag, reason, d}, store, topic) when tag in [:ok, :pending],
    do: {tag, reason, monitor_fields(d, store, topic)}

  defp with_monitor({:seen, state, reason, d}, store, topic),
    do: {:seen, state, reason, monitor_fields(d, store, topic)}

  defp with_monitor(other, _store, _topic), do: other

  defp monitor_fields(d, store, topic) do
    wrong = d["state"] in ["healed", "diverged"]
    base = %{"extra" => d["extra"] || 0, "prefix" => not wrong}

    case CopyCheck.dups(store, topic) do
      {:ok, n} ->
        Map.merge(d, Map.put(base, "dups", n))

      {:error, e} ->
        Logger.warning("copy check dups #{topic}: #{inspect(e, limit: 5)}")
        Map.merge(d, base)
    end
  end

  defp result({:ok, %{"state" => "same"} = r}),
    do:
      {:ok, if(r["held"], do: "prefix, #{r["held"]} held elsewhere", else: "prefix"),
       data(r, ~w(count hash home_seq upto held explained))}

  defp result({:ok, %{"state" => state} = r}) when state in ["healed", "filled", "explained"],
    do:
      {:pending, "#{state} #{inspect(r["from_seq"] || r["seqs"] || r["held"], limit: 10)}",
       data(r, ~w(state from_seq seqs not_filled held explained open extra set_aside))}

  defp result({:ok, %{"state" => state} = r}) do
    Logger.warning("copy check #{inspect(r, limit: 10)}")
    {:seen, "degraded", state, data(r, ~w(state from_seq seqs held explained extra))}
  end

  defp result({:error, :no_cap}), do: {:error, "the node cannot answer copy checks (no ask cap)"}
  defp result({:error, reason}), do: {:error, to_string_reason(reason)}

  # the records copy rides on the event check: its digest goes in the same seen data, its failure is logged only
  defp with_records(result, {:ok, r}) do
    put = &Map.put(&1, "records", Map.take(r, ~w(state count hash)))

    case result do
      {:ok, reason, d} -> {:ok, reason, put.(d)}
      {:pending, reason, d} -> {:pending, reason, put.(d)}
      {:seen, st, reason, d} -> {:seen, st, reason, put.(d)}
      other -> other
    end
  end

  defp with_records(result, {:error, e}) do
    Logger.warning("records copy: #{inspect(e, limit: 5)}")
    result
  end

  defp data(r, keys),
    do: r |> Map.take(keys) |> Map.merge(%{"checked_ms" => now(), "mode" => "new"})

  defp to_string_reason(r) when is_binary(r), do: r
  defp to_string_reason(r), do: inspect(r)

  defp now, do: System.os_time(:millisecond)
end
