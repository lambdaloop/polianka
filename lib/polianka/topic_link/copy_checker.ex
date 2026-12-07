defmodule Polianka.TopicLink.CopyChecker do
  @moduledoc """
  The hub's reconciler for `copy_check` records (lane G, spec `CopyIsPrefix`, `CopyConverges`): one wanted record
  per linked topic (id = topic, home hub, decider and owner `"hub"`), whose seen half says the hub copy of the topic
  is a prefix of the node's store (`Polianka.TopicLink.CopyCheck.check/1`).

  Seen data: `count`, `hash` (of the hub copy up to `upto`), `home_seq` (the node's head), `checked_ms`, `mode`, and
  `explained`/`held` (blocks whose holes are node ids the hub holds in another topic, `CopyCheck.check/1`): each pass
  hands the last `explained` back to the check, so those blocks are compared once.

  Switch (`Polianka.Records.Switch`, kind `copy_check`, per topic):

    * `"old"`: nothing runs, no record is written (the hub keeps only its seq-based gap check);
    * `"shadow"`: the old path acts, the check only compares: a diverged copy and holes are reported
      (`"diverged"`, `"holes"`, nothing written) and `Polianka.Records.Shadow` logs any topic whose copy is not a
      prefix (old view: the copy is assumed fine); blocks whose only holes are held elsewhere are still recorded as
      explained;
    * `"new"`: a diverged copy is healed (`Polianka.TopicLink.Hub.heal_from/3`) and holes are filled: the hub pulls
      the node's rows by seq and its copy owner writes them (`Polianka.TopicLink.Hub.fill/4`, idempotent by seq).
      A copy with holes is checked again on the next pass, not after `every_ms`.

  `run_now/2` runs a topic's check now (operator, rpc).

  The sweep (`keys/1`) plants the wanted record for every linked topic not in `"old"` and checks again after
  `every_ms` (default 10 minutes); a repair is confirmed by the next pass (`pending`).

  State (runner `:state`, defaults when nil): `store` (`Polianka.EventStore`), `hub` (`Polianka.TopicLink.Hub`),
  `every_ms`.
  """

  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.{Shadow, Store, Switch}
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

    for {topic, %{up: true}} <- links(st.hub), Switch.mode(st.store, @kind, topic) != "old" do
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
  def fetch({@kind, topic}, st), do: {:ok, Switch.mode(conf(st).store, @kind, topic)}

  @impl true
  def reconcile(_item, {:error, _} = e, _st), do: e
  def reconcile(item, {:ok, mode}, st), do: reconcile(item, mode, st)
  def reconcile(_item, "old", _st), do: :unchanged

  def reconcile(%{wanted: w, seen: s}, mode, st) do
    st = conf(st)
    if recent?(w, s, mode, st.every_ms), do: :unchanged, else: check(w.id, mode, st, explained(s))
  end

  # in new, unfilled holes (a check before fills were built, or a shadow pass) are filled now, not after `every`
  defp recent?(w, s, mode, every) do
    s != nil and s.seen_version == w.version and s.state in ["ok", "degraded"] and
      not (mode == "new" and s.data["state"] == "holes") and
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

  defp check(topic, mode, st, explained) do
    env = %{
      store: st.store,
      topic: topic,
      ask: &Hub.ask(st.hub, topic, &1, &2),
      heal: &Hub.heal_from(st.hub, topic, &1),
      put: &Hub.fill(st.hub, topic, &1, 30_000),
      repair: mode == "new",
      fill: mode == "new",
      explained: explained
    }

    res = CopyCheck.check(env)
    if mode == "shadow", do: shadow(topic, res)
    res |> result(mode) |> with_records(RecordsCopy.sync(env))
  end

  # old path: no check, the copy is taken as a prefix; new path: what the check found. The old side is a
  # constant, so a found gap (holes, missing or extra rows) is the check doing its job, not a regression: it is
  # counted as explained. Anything else (a crash, an unknown answer) stays an unexplained diff.
  defp shadow(topic, res) do
    state =
      case res do
        {:ok, %{"state" => s}} -> s
        _ -> nil
      end

    new = fn -> %{"prefix" => state in ["same", nil]} end
    Shadow.run(@kind, topic, %{"prefix" => true}, new, explain: &explain(state, &1))
  end

  @doc false
  def explain(state, _diffs) when is_binary(state) and state != "same",
    do: "the old path never checks the copy; the check found #{state}"

  def explain(_state, _diffs), do: nil

  defp result({:ok, %{"state" => "same"} = r}, mode),
    do:
      {:ok, if(r["held"], do: "prefix, #{r["held"]} held elsewhere", else: "prefix"),
       data(r, mode, ~w(count hash home_seq upto held explained))}

  defp result({:ok, %{"state" => state} = r}, mode) when state in ["healed", "filled", "explained"],
    do:
      {:pending, "#{state} #{inspect(r["from_seq"] || r["seqs"] || r["held"], limit: 10)}",
       data(r, mode, ~w(state from_seq seqs not_filled held explained open))}

  defp result({:ok, %{"state" => state} = r}, mode) do
    Logger.warning("copy check #{inspect(r, limit: 10)}")
    {:seen, "degraded", state, data(r, mode, ~w(state from_seq seqs held explained))}
  end

  defp result({:error, :no_cap}, _mode), do: {:error, "the node cannot answer copy checks (no ask cap)"}
  defp result({:error, reason}, _mode), do: {:error, to_string_reason(reason)}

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

  defp data(r, mode, keys),
    do: r |> Map.take(keys) |> Map.merge(%{"checked_ms" => now(), "mode" => mode})

  defp to_string_reason(r) when is_binary(r), do: r
  defp to_string_reason(r), do: inspect(r)

  defp now, do: System.os_time(:millisecond)
end
