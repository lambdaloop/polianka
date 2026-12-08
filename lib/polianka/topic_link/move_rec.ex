defmodule Polianka.TopicLink.MoveRec do
  @moduledoc """
  Owner of `topic_move` requests on the hub (lane H): moving a topic from machine A to machine B as a stored step
  machine (spec c10 rule 10), so a crash anywhere resumes from the stored step and never half-moves a topic.

  A request (`request_move/5`, a fresh id `move:<topic>:<wanted version>:<token>` per call, parent
  `topic_home:<topic>`) carries `data: %{"topic", "from", "to"}`. The hub runner moves it:

    * `new` -> `accepted`: the topic has a `topic_home` wanted on `from`, `to` differs and no other move of the topic
      is open; otherwise `failed` with the reason.
    * `accepted` -> `running` step `"released"`: ONE store write holds the `topic_home` wanted
      `%{"home" => to, "from" => from}` (a compare-and-set on the version it read) and the advance that stores that
      version `"v"`. A request cancelled meanwhile makes the advance, and so the whole write, fail: a cancelled move
      never moves the home.
    * step `"released"` -> step `"started"`: the old home's seen says `"released"` at `v` (`HANDOFF_WAIT`).
    * step `"started"` -> `done`: the new home's seen says `"running"` (or `"closed"`) at `v`. The owner catalog row
      (`Polianka.TopicLink.Catalog`) is rewritten from the new home in the same pass: the mirror c13 rule 4 rolls
      back to (`Polianka.TopicLink.HomeBackfill.mirror/3`). Then a separate compare-and-set write drops `"from"` from
      the wanted (still at `v` and naming `to`), so the finished move no longer names the old home; the new home takes
      the new version up without stopping.
    * a passed `deadline_ms` -> `failed`, with the step it stopped at. Once the wanted names `to` the reason says the
      move is still in progress (the homes keep handing over); Lili decides, and writing the home back undoes it.

  `cancel_move/3` cancels a move as its sender: one store write cancels the request and, when the wanted already
  names `to` at the move's version, writes the home back to `from` (a new version; the would-be home releases). A
  cancel that raced the hub's own `accepted -> running` write is finished by the hub: every sweep
  (`keys/1`) writes the home back for a cancelled move whose version is still the wanted one.

  The sweep also runs the `topic_home` backfill from the catalog (`HomeBackfill.run/2`, c13 rule 2).

  Waiting steps answer `:unchanged`; the hub runner revisits open moves on its sweep (`sweep_ms`).
  State (runner `:state`): `%{store:, core:}` (defaults `Polianka.EventStore` and this host, the live node's).
  """
  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.{Reconciler, Record, Store}
  alias Polianka.TopicLink.HomeBackfill

  @kind "topic_move"
  @home "topic_home"
  @writer "hub"
  @open ["new", "accepted", "running"]

  @doc "The record kind this reconciler owns."
  def kind, do: @kind

  @doc """
  Ask the hub to move `topic` to machine `to`, as `writer` (`"lili"` or `"hub"`). Every call makes a new request
  (a fresh id), so a retry after a refused move is a new request, never a silent no-op. Options: `:deadline_ms`
  (absolute, default now + 10 min), `:id` (retry an earlier call idempotently: the same id with the same `to` while
  it is open answers that request; a final one or a different `to` is `{:error, {:id_taken, state}}`).
  Returns `{:ok, request}` or the store's error.
  """
  def request_move(store, writer, topic, to, opts \\ []) do
    %{wanted: w} = Store.pair(store, @home, topic)
    from = w && (w.data || %{})["home"]
    id = Keyword.get_lazy(opts, :id, fn -> fresh_id(topic, (w && w.version) || 0) end)
    deadline = Keyword.get(opts, :deadline_ms, System.system_time(:millisecond) + 600_000)

    case Store.get(store, @kind, id, "request") do
      nil ->
        Store.request(store, writer, @kind, id, %{
          owner: @writer,
          topic: topic,
          parent: "#{@home}:#{topic}",
          deadline_ms: deadline,
          data: %{"topic" => topic, "from" => from, "to" => to}
        })

      %Record{state: st, data: %{"to" => ^to}} = r when st in @open ->
        {:ok, r}

      %Record{state: st} ->
        {:error, {:id_taken, st}}
    end
  end

  defp fresh_id(topic, n),
    do: "move:#{topic}:#{n}:#{System.system_time(:millisecond)}-#{System.unique_integer([:positive])}"

  @doc """
  Cancel the move `id` as its sender `writer`, in one store write: the request goes `cancelled` and, when the wanted
  home already names `to` at the move's version, the wanted home goes back to `from`. `{:error, :already_started}`
  once the new home runs (move it back with a new move), `{:error, {:final, state}}` for a closed request.
  Returns `{:ok, request}` or `{:error, reason}`.
  """
  def cancel_move(store, writer, id) do
    with %Record{} = r <- Store.get(store, @kind, id, "request") || {:error, :not_found},
         :ok <- cancellable(r),
         ops = back_ops(store, r) ++ [{:advance, @kind, id, "cancelled", %{reason: "cancelled by #{writer}"}}],
         {:ok, recs} <- Store.write(store, writer, ops) do
      cancelled = Enum.find(recs, &(&1.kind == @kind)) || Store.get(store, @kind, id, "request")
      # the hub wrote the home between our read and our write: write it back now (the sweep would, too)
      _ = roll_back(store, writer, cancelled)
      {:ok, cancelled}
    end
  end

  defp cancellable(%Record{} = r) do
    cond do
      Record.final?(r) -> {:error, {:final, r.state}}
      (r.data || %{})["step"] == "started" -> {:error, :already_started}
      true -> :ok
    end
  end

  # the want that puts the home back, as long as the wanted is still the version this move wrote
  defp back_ops(store, %Record{data: d}) do
    %{"topic" => topic, "from" => from, "to" => to} = d

    case {d["v"], Store.get(store, @home, topic, "wanted")} do
      {v, %Record{version: v, data: %{"home" => ^to}}} when is_integer(v) ->
        [{:want, @home, topic, %{merge: %{"home" => from, "from" => to}, expect: v, reason: "move #{to} cancelled"}}]

      _ ->
        []
    end
  end

  defp roll_back(store, writer, %Record{state: "cancelled"} = r) do
    case back_ops(store, r) do
      [] -> {:ok, :unchanged}
      ops -> Store.write(store, writer, ops)
    end
  end

  defp roll_back(_store, _writer, _r), do: {:ok, :unchanged}

  @impl true
  def fetch({@kind, _id}, _state), do: {:ok, nil}

  @doc """
  Sweep keys: every open move. On the way it finishes cancels that raced the hub (see the moduledoc) and backfills
  `topic_home` (c13 rule 2). A failing piece is logged and never stops the sweep.
  """
  @impl true
  def keys(state) do
    store = store(state)
    guarded("backfill", fn -> HomeBackfill.run(store, core: core(state)) end)
    guarded("cancel rollback", fn -> finish_cancels(store) end)
    for r <- Store.list(store, kind: @kind, states: @open), do: {@kind, r.id}
  end

  defp finish_cancels(store) do
    for r <- Store.list(store, kind: @kind, states: ["cancelled"]), is_integer((r.data || %{})["v"]) do
      roll_back(store, @writer, r)
    end
  end

  defp guarded(what, fun) do
    fun.()
  rescue
    e -> Logger.warning("topic_move sweep: #{what} failed: #{Exception.message(e)}")
  catch
    :exit, why -> Logger.warning("topic_move sweep: #{what} failed: #{inspect(why, limit: 5)}")
  end

  @impl true
  def reconcile(%Record{state: st} = r, _actual, state) when st in @open do
    store = store(state)

    # a move that finished in time is done even when the pass comes late
    done = if st == "running", do: wait(store, r)

    cond do
      match?({:advance, "done", _, _}, done) -> done
      past_deadline?(r) -> {:error, deadline_text(store, r)}
      st == "new" -> accept(store, r)
      st == "accepted" -> want_home(store, r)
      true -> done
    end
  end

  def reconcile(_r, _actual, _state), do: :unchanged

  @impl true
  def finish(%Record{} = r, {:move, ops, reason, data}, ctx) do
    case Store.write(ctx.store, ctx.writer, ops ++ [{:advance, @kind, r.id, "running", %{reason: reason, data: data}}]) do
      {:ok, _} = ok -> ok
      {:error, {_i, {:final, _}}} -> {:ok, :unchanged}
      {:error, _} = e -> e
    end
  end

  def finish(%Record{} = r, {:advance, "done", _reason, _data} = result, ctx) do
    with {:ok, _} = ok <- Reconciler.write_result(r, result, ctx) do
      %{"topic" => topic, "to" => to} = r.data
      guarded("clear from", fn -> clear_from(ctx.store, ctx.writer, r) end)
      guarded("catalog mirror", fn -> HomeBackfill.mirror(ctx.store, topic, to: to) end)
      ok
    end
  end

  def finish(item, result, ctx), do: Reconciler.write_result(item, result, ctx)

  # the move is over: drop the old home from the wanted (a new version the new home takes up without stopping), as
  # long as the wanted is still the one this move wrote. Its own write after the done, so a lost race never fails it.
  defp clear_from(store, writer, %Record{id: id, data: d}) do
    %{"topic" => topic, "from" => from, "to" => to, "v" => v} = d

    with %Record{version: ^v, data: %{"home" => ^to, "from" => ^from}} <- Store.get(store, @home, topic, "wanted"),
         {:error, why} <-
           Store.want(store, writer, @home, topic, %{merge: %{"from" => nil}, expect: v, reason: "move #{id} done"}) do
      Logger.warning("topic_move #{id}: clearing from on #{topic} failed: #{inspect(why, limit: 5)}")
    end
  end

  defp deadline_text(store, %Record{data: d} = r) do
    base = "deadline passed at step #{step(r)}"
    w = Store.get(store, @home, d["topic"], "wanted")

    if is_integer(d["v"]) and w != nil and w.version == d["v"] and (w.data || %{})["home"] == d["to"] do
      base <>
        ": the move is still in progress, topic_home still wants #{d["topic"]} on #{d["to"]} (version #{w.version})" <>
        " and #{d["to"]} starts once #{d["from"]} released; write the home back to #{d["from"]} to undo it"
    else
      base <> ": nothing moved, #{d["topic"]} stays on #{d["from"]}"
    end
  end

  defp accept(store, %Record{id: id, data: d}) do
    topic = d["topic"]
    w = Store.get(store, @home, topic, "wanted")

    cond do
      w == nil or Record.ending?(w) ->
        {:error, "#{topic} has no home record"}

      d["to"] in [nil, ""] or d["to"] == d["from"] ->
        {:error, "#{topic} already lives on #{inspect(d["to"])}"}

      (w.data || %{})["home"] != d["from"] ->
        {:error, "#{topic} lives on #{(w.data || %{})["home"]}, not #{d["from"]}"}

      other_open?(store, topic, id) ->
        {:error, "another move of #{topic} is open"}

      true ->
        {:advance, "accepted", "moving #{topic} from #{d["from"]} to #{d["to"]}"}
    end
  end

  defp other_open?(store, topic, id),
    do: Enum.any?(Store.list(store, kind: @kind, topic: topic, states: @open), &(&1.id != id))

  # one write with the advance (finish/3); a wanted already on `to` from `from` (an operator, or a lost reply) is
  # taken as is
  defp want_home(store, %Record{data: d}) do
    %{"topic" => topic, "from" => from, "to" => to} = d
    w = Store.get(store, @home, topic, "wanted")
    wd = (w && w.data) || %{}
    reason = "home wanted on #{to}"

    cond do
      w == nil or Record.ending?(w) ->
        {:error, "#{topic} has no home record"}

      wd["home"] == to and wd["from"] == from ->
        {:advance, "running", reason, %{"step" => "released", "v" => w.version}}

      wd["home"] != from ->
        {:error, "the home of #{topic} changed before the move: it is #{wd["home"]}"}

      true ->
        want = {:want, @home, topic, %{merge: %{"home" => to, "from" => from}, expect: w.version, reason: reason}}
        {:move, [want], reason, %{"step" => "released", "v" => w.version + 1}}
    end
  end

  defp wait(store, %Record{data: d}) do
    %{"topic" => topic, "from" => from, "to" => to, "v" => v} = d
    %{wanted: w, seen: s} = Store.pair(store, @home, topic)

    cond do
      w == nil or w.version != v or (w.data || %{})["home"] != to ->
        {:error, "the home of #{topic} changed during the move"}

      seen?(s, v, "running", to) ->
        {:advance, "done", "#{topic} runs on #{to}", %{"step" => "started"}}

      seen?(s, v, "closed", to) ->
        {:advance, "done", "#{topic} moved to #{to}, closed there", %{"step" => "started"}}

      d["step"] == "released" and seen?(s, v, "released", from) ->
        {:advance, "running", "#{from} released #{topic}", %{"step" => "started"}}

      true ->
        :unchanged
    end
  end

  defp seen?(s, v, state, host),
    do: s != nil and s.seen_version == v and s.state == state and (s.data || %{})["home"] == host

  defp past_deadline?(%Record{deadline_ms: d}), do: is_integer(d) and System.system_time(:millisecond) > d
  defp step(%Record{state: st, data: d}), do: (d || %{})["step"] || st

  defp store(state), do: (is_map(state) && state[:store]) || Polianka.EventStore
  defp core(state), do: (is_map(state) && state[:core]) || nil
end
