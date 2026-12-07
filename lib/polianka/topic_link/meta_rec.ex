defmodule Polianka.TopicLink.MetaRec do
  @moduledoc """
  Owner of `topic_meta` on the hub (lane H): a topic's name. The wanted half (id = topic, deciders Lili, a manager or
  the hub) says `data: %{"name" => name, "slug" => slug}`; a rename is a new version (`rename/4`), an undo writes
  the previous name as a new version. The hub applies it with today's rename path
  (`PoliankaWeb.Actions.rename_topic/3`, a `topic.renamed` event) and writes seen `"ok"` at the version, or
  `"error"` with the reason (`name_taken`, `not_found`, an empty name).

  Backfill (c13 rule 2): every sweep (`keys/1`) writes one wanted per topic of the projection that has none, with
  the projection's current name, as `hub` (`expect: 0`, never over a decision).

  Modes (`Polianka.Records.Switch`, kind `topic_meta`): `old` does nothing, `shadow` compares the wanted name with
  the projection's (`Polianka.Records.Shadow`) and writes nothing, `new` renames and writes seen.

  State (runner `:state`): `%{store:, world:}`; `world` is a module or `{module, arg}` with `name(topic)`,
  `rename(topic, name)` (an undo:
  `rename(topic, name, undo_of: seq)`) and `topics()` (defaults: this module's projection callbacks, `Polianka.EventStore`).
  """
  use Polianka.Records.Reconciler

  require Logger

  alias Polianka.Records.{Reconciler, Record, Shadow, Store, Switch}

  @kind "topic_meta"
  @writer "hub"

  @doc "The record kind this reconciler owns."
  def kind, do: @kind

  @doc """
  Rename `topic` to `name` as `writer` (`"lili"`, `"manager:..."` or `"hub"`): a new wanted version. Returns
  `{:ok, wanted}` or the store's error. The hub's answer is the seen half at that version. An undo
  (`PoliankaWeb.Actions.undo_rename/3`) passes `undo_of`, the seq of the `topic.renamed` it reverts: it is kept in the
  wanted data and the hub's apply writes it on its `topic.renamed`, so the history still reads as an undo.
  """
  def rename(store, writer, topic, name, undo_of \\ nil) do
    data = %{"name" => name, "slug" => name}
    data = if undo_of == nil, do: data, else: Map.put(data, "undo_of", undo_of)
    reason = if undo_of == nil, do: "rename to #{name}", else: "undo rename #{undo_of}: back to #{name}"
    Store.want(store, writer, @kind, topic, %{topic: topic, owner: @writer, data: data, reason: reason})
  end

  @doc """
  How a rename from Lili or a manager (`PoliankaWeb.Actions.rename_topic/3`) goes: `{:record, store}` when the
  `topic_meta` switch is `new` for `topic` (it becomes a wanted version, the hub applies it), else `:direct` (today's
  `topic.renamed` append). `direct: true` (the hub's own apply) is always `:direct`; a switch that cannot be read is
  `:direct`. Opts: `:records_store` (default `Polianka.EventStore`).
  """
  def route(topic, opts \\ []) do
    store = Keyword.get(opts, :records_store, Polianka.EventStore)
    if !opts[:direct] and Switch.mode(store, @kind, topic) == "new", do: {:record, store}, else: :direct
  catch
    kind, reason -> Polianka.Safe.fallback(:meta_rec_route, kind, reason, :direct)
  end

  @doc """
  The checked rename (`row` = the topic's projection row, `name` its new slug) as a wanted version by
  `opts[:writer]`, the caller's record writer: the web menu is Lili's (`"lili"`, the default), the CLI passes the
  writer of the actor it names (`Polianka.Records.Settings.writer/1`: `"manager:<sid>"` for a manager, `"lili"` for a
  terminal that names nobody). `opts[:undo_of]` marks an undo (`rename/5`).
  `{:ok, %{"topic", "name", "title", "from", "pending" => true, "version"}}`.
  """
  def want_reply(store, topic, row, name, opts \\ []) do
    with {:ok, w} <- rename(store, Keyword.get(opts, :writer, "lili"), topic, name, Keyword.get(opts, :undo_of)) do
      {:ok,
       %{
         "topic" => topic,
         "name" => name,
         "title" => row["title"] || "",
         "from" => row["name"],
         "pending" => true,
         "version" => w.version
       }}
    end
  end

  @impl true
  def fetch({@kind, topic}, state) do
    case world(state, :name, [topic]) do
      {:ok, name} -> {:ok, name}
      {:error, why} -> {:error, "cannot read the name of #{topic}: #{inspect(why, limit: 5)}"}
    end
  end

  @impl true
  def reconcile(%{wanted: nil}, _actual, _state), do: :skip

  def reconcile(%{wanted: %Record{} = w} = pair, actual, state) do
    case Switch.mode(store(state), @kind, w.id) do
      "new" -> apply_name(pair, actual, state)
      "shadow" -> shadow(w, actual)
      _ -> :skip
    end
  end

  defp apply_name(%{wanted: w, seen: s}, actual, state) do
    want = (w.data || %{})["name"]

    cond do
      Record.ending?(w) -> {:seen, "gone", "topic_meta ended", %{}}
      match?({:error, _}, actual) -> actual
      actual == {:ok, want} and seen_ok?(w, s) -> :unchanged
      actual == {:ok, want} -> {:ok, "named #{want}"}
      true -> rename_now(w.id, want, (w.data || %{})["undo_of"], state)
    end
  end

  # an undo goes to the world's `rename(topic, name, undo_of: seq)`, a plain rename to `rename(topic, name)`
  defp rename_now(topic, want, undo_of, state) do
    args = if undo_of == nil, do: [topic, want], else: [topic, want, [undo_of: undo_of]]

    case world(state, :rename, args) do
      {:ok, %{"name" => ^want}} -> {:ok, "renamed to #{want}"}
      {:ok, %{"name" => other}} -> {:error, "renamed to #{other}, not #{want}"}
      {:ok, _} -> {:ok, "renamed to #{want}"}
      {:error, :empty_name} -> {:error, "empty name"}
      {:error, {:name_taken, by}} -> {:error, "name_taken: #{want} is the name of #{by}"}
      {:error, :not_found} -> {:error, "not_found: no topic #{topic}"}
      {:error, why} -> {:error, "rename failed: #{inspect(why, limit: 5)}"}
    end
  end

  defp seen_ok?(w, s), do: s != nil and s.seen_version == w.version and s.state == "ok"

  # a failed read of the name (the node is down or busy) has no old answer to compare: logged, not counted
  defp shadow(w, {:error, cause}) do
    Logger.info("topic_meta shadow #{w.id}: skipped, #{cause}")
    :skip
  end

  defp shadow(w, actual) do
    old = %{name: with({:ok, n} <- actual, do: n)}
    Shadow.compare(@kind, w.id, old, %{name: (w.data || %{})["name"]})
    :skip
  end

  @impl true
  def finish(_item, :skip, _ctx), do: {:ok, :unchanged}
  def finish(item, result, ctx), do: Reconciler.write_result(item, result, ctx)

  @doc """
  Sweep keys: the backfill (see the moduledoc), then every `topic_meta` wanted whose seen is not at its version. A
  failing backfill is logged and never stops the sweep.
  """
  @impl true
  def keys(state) do
    store = store(state)
    backfill(store, state)

    for %Record{} = w <- Store.list(store, kind: @kind, half: "wanted"),
        not Store.caught_up?(Store.pair(store, @kind, w.id)),
        do: {@kind, w.id}
  end

  @doc "Write a wanted name for every projection topic that has none. Returns `{:ok, written}`."
  def backfill(store, state \\ nil) do
    case world(state, :topics, []) do
      {:ok, topics} ->
        {:ok, Enum.count(topics, fn {topic, name} -> backfill_one(store, topic, name) end)}

      {:error, why} ->
        Logger.info("topic_meta backfill skipped: #{inspect(why, limit: 5)}")
        {:ok, 0}
    end
  rescue
    e ->
      Logger.warning("topic_meta backfill failed: #{Exception.message(e)}")
      {:ok, 0}
  catch
    :exit, why ->
      Logger.warning("topic_meta backfill failed: #{inspect(why, limit: 5)}")
      {:ok, 0}
  end

  defp backfill_one(_store, _topic, name) when name in [nil, ""], do: false

  defp backfill_one(store, topic, name) do
    with nil <- Store.get(store, @kind, topic, "wanted"),
         fields = %{topic: topic, owner: @writer, data: %{"name" => name, "slug" => name}, expect: 0},
         {:ok, %Record{}} <- Store.want(store, @writer, @kind, topic, Map.put(fields, :reason, "backfill")) do
      true
    else
      _ -> false
    end
  end

  # --- default world: the projection and today's rename path

  @doc false
  def name(topic) do
    with {:ok, ts} <- PoliankaWeb.Read.table(topic, "topics"),
         %{} = row <- Enum.find(ts, &(&1["id"] == topic)) || {:error, :not_found},
         do: {:ok, row["name"]}
  end

  # the hub's apply: `direct: true`, so it does not write a wanted version again
  @doc false
  def rename(topic, name), do: PoliankaWeb.Actions.rename_topic(topic, name, direct: true)

  @doc false
  def rename(topic, name, opts) when is_list(opts),
    do: PoliankaWeb.Actions.rename_topic(topic, name, [direct: true] ++ Keyword.take(opts, [:undo_of]))

  @doc false
  def topics do
    # a topic still loading has no name yet: the next sweep backfills it
    with {:ok, list} <- PoliankaWeb.Read.topics(),
         do: {:ok, for(%{id: id, slug: slug} = s <- list, s[:loading] != true, do: {id, slug})}
  end

  defp store(state), do: (is_map(state) && state[:store]) || Polianka.EventStore

  defp world(state, fun, args) do
    case (is_map(state) && state[:world]) || __MODULE__ do
      {mod, arg} -> apply(mod, fun, [arg | args])
      mod -> apply(mod, fun, args)
    end
  end
end
