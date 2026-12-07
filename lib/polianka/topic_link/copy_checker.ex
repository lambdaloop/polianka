defmodule Polianka.TopicLink.CopyChecker do
  @moduledoc """
  The hub's reconciler for `copy_check` records (lane G, spec `CopyIsPrefix`, `CopyConverges`): one wanted record
  per linked topic (id = topic, home hub, decider and owner `"hub"`), whose seen half says the hub copy of the topic
  is a prefix of the node's store (`Polianka.TopicLink.CopyCheck.check/1`).

  Seen data: `count`, `hash` (of the hub copy up to `upto`), `home_seq` (the node's head), `checked_ms`, `mode`.

  Switch (`Polianka.Records.Switch`, kind `copy_check`, per topic):

    * `"old"`: nothing runs, no record is written (the hub keeps only its seq-based gap check);
    * `"shadow"`: the check runs without repairing (`repair: false`) and `Polianka.Records.Shadow` logs any topic
      whose copy is not a prefix (old view: the copy is assumed fine);
    * `"new"`: a diverged copy is healed (`Polianka.TopicLink.Hub.heal_from/3`), holes are filled from the node.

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
    if recent?(w, s, st.every_ms), do: :unchanged, else: check(w.id, mode, st)
  end

  defp recent?(w, s, every) do
    s != nil and s.seen_version == w.version and s.state in ["ok", "degraded"] and
      is_integer(s.data["checked_ms"]) and now() - s.data["checked_ms"] < every
  end

  defp check(topic, mode, st) do
    env = %{
      store: st.store,
      topic: topic,
      ask: &Hub.ask(st.hub, topic, &1, &2),
      heal: &Hub.heal_from(st.hub, topic, &1),
      repair: mode == "new"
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
    do: {:ok, "prefix", data(r, mode, ~w(count hash home_seq upto))}

  defp result({:ok, %{"state" => state} = r}, mode) when state in ["healed", "filled"],
    do: {:pending, "#{state} #{inspect(r["from_seq"] || r["seqs"])}", data(r, mode, ~w(state from_seq seqs))}

  defp result({:ok, %{"state" => state} = r}, mode) do
    Logger.warning("copy check #{inspect(r, limit: 10)}")
    {:seen, "degraded", state, data(r, mode, ~w(state from_seq seqs dups))}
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
