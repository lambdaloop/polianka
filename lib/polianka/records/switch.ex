defmodule Polianka.Records.Switch do
  @moduledoc """
  The migration switch (spec c13, c14 contract 0.7): one stored wanted record per kind and topic saying which
  path that kind of traffic takes on that topic.

    * kind `"switch"`, id `"<kind>:<topic>"`, `data: %{"mode" => "old" | "shadow" | "new"}`;
    * written by a decider (`lili`, `manager:<sid>`, `hub`), owned by `node:<topic>`, which writes the seen half
      (`applied/4`) once it runs the mode, so a flip is done when `Store.caught_up?/1` holds (c10 rule 2).

  Modes: `"old"` the old path only (the default when there is no record); `"shadow"` the old path acts and the
  records path computes what it would do for `Polianka.Records.Shadow` to compare; `"new"` the records path acts.

  Rollback (c13 rule 4) is one flag: config key `:records_rollback` true forces `"old"` for every kind and topic,
  whatever the records say. A per-topic rollback is a flip back with `set/5`.

  Links (c13 rule 5): a link switches only when both ends can read records. Each side sends `caps/0` in `hello`;
  `link_mode/4` gives `"old"` for a `"new"` switch while the peer's capabilities lack the kind.
  """

  alias Polianka.Records.{Kinds, Record, Store}

  @kind "switch"
  @modes ~w(old shadow new)
  @proto "records/1"

  @type mode :: String.t()

  def kind, do: @kind
  def modes, do: @modes

  @doc "Record id of the switch for `kind` on `topic`."
  @spec id(String.t(), String.t()) :: String.t()
  def id(kind, topic) when is_binary(kind) and is_binary(topic), do: kind <> ":" <> topic

  @doc "Owner identity of a topic's switch records."
  def owner(topic), do: "node:" <> topic

  @doc """
  Mode in force for `kind` on `topic`: `"old"` under rollback, when there is no switch record, or when the record
  is ending; otherwise the stored mode.
  """
  @spec mode(Store.store(), String.t(), String.t()) :: mode()
  def mode(store, kind, topic) do
    if rollback?(), do: "old", else: stored_mode(store, kind, topic)
  end

  @doc "The stored mode, ignoring the rollback flag (for pages and monitors)."
  @spec stored_mode(Store.store(), String.t(), String.t()) :: mode()
  def stored_mode(store, kind, topic) do
    case Store.get(store, @kind, id(kind, topic), "wanted") do
      %Record{state: "active", data: %{"mode" => m}} when m in @modes -> m
      _ -> "old"
    end
  end

  def old?(store, kind, topic), do: mode(store, kind, topic) == "old"
  def shadow?(store, kind, topic), do: mode(store, kind, topic) == "shadow"
  def new?(store, kind, topic), do: mode(store, kind, topic) == "new"

  @doc """
  Set the mode as `writer` (a decider of `"switch"`). Setting the mode already stored writes nothing and returns
  `{:ok, :unchanged}`. Errors: `{:error, :bad_mode}`, `{:error, {:unknown_kind, kind}}`, or the store's rejection.
  """
  @spec set(Store.store(), String.t(), String.t(), String.t(), mode()) ::
          {:ok, Record.t() | :unchanged} | {:error, term()}
  def set(store, writer, kind, topic, mode) do
    cond do
      mode not in @modes ->
        {:error, :bad_mode}

      Kinds.get(kind) == nil ->
        {:error, {:unknown_kind, kind}}

      true ->
        case Store.get(store, @kind, id(kind, topic), "wanted") do
          %Record{state: "active", data: %{"mode" => ^mode}} ->
            {:ok, :unchanged}

          _ ->
            Store.want(store, writer, @kind, id(kind, topic),
              topic: topic,
              owner: owner(topic),
              data: %{"mode" => mode},
              reason: "switch #{kind} on #{topic} to #{mode}"
            )
        end
    end
  end

  @doc """
  The owner (`node:<topic>`) reports that it now runs the stored mode: writes the seen half at the current wanted
  version. `{:ok, :no_switch}` when there is no record.
  """
  @spec applied(Store.store(), String.t(), String.t(), String.t()) :: {:ok, Record.t() | :no_switch} | {:error, term()}
  def applied(store, kind, topic, reason \\ nil) do
    case Store.get(store, @kind, id(kind, topic), "wanted") do
      nil ->
        {:ok, :no_switch}

      %Record{version: v, data: data} ->
        m = Map.get(data, "mode", "old")

        Store.see(store, owner(topic), @kind, id(kind, topic),
          seen_version: v,
          data: %{"mode" => m},
          reason: reason || "running #{m}"
        )
    end
  end

  @doc "True when the owner has applied the current wanted mode (c10 rule 2)."
  def applied?(store, kind, topic), do: Store.caught_up?(Store.pair(store, @kind, id(kind, topic)))

  @doc "Every switch record of `topic` (or of every topic with nil): `%{kind => mode}` per topic."
  @spec table(Store.store(), String.t() | nil) :: %{String.t() => %{String.t() => mode()}}
  def table(store, topic \\ nil) do
    filters = [kind: @kind, half: "wanted"] ++ if(topic, do: [topic: topic], else: [])

    for %Record{state: "active", topic: t, id: rid, data: %{"mode" => m}} <- Store.list(store, filters),
        reduce: %{} do
      acc ->
        [k | _] = String.split(rid, ":", parts: 2)
        Map.update(acc, t, %{k => m}, &Map.put(&1, k, m))
    end
  end

  @doc "The global rollback flag (config `:records_rollback`)."
  @spec rollback?() :: boolean()
  def rollback?, do: Polianka.Config.get(:records_rollback) == true

  @doc """
  Capability strings this build sends in `hello`: `"records/1"` (it can pull records by cursor) and
  `"records/1:<kind>"` for every kind in `Polianka.Records.Kinds` (a lane adds its kind there in the build that can
  read it).
  """
  @spec caps() :: [String.t()]
  def caps, do: [@proto | Enum.map(Kinds.names(), &kind_cap/1)]

  def kind_cap(kind), do: @proto <> ":" <> kind

  @doc "True when a peer's `hello` capabilities say it reads records at all."
  @spec topic_ready?(Enumerable.t() | nil) :: boolean()
  def topic_ready?(nil), do: false
  def topic_ready?(hello_caps), do: Enum.member?(hello_caps, @proto)

  @doc "True when a peer's `hello` capabilities say it reads records of `kind`."
  @spec topic_ready?(Enumerable.t() | nil, String.t()) :: boolean()
  def topic_ready?(nil, _kind), do: false
  def topic_ready?(hello_caps, kind), do: topic_ready?(hello_caps) and Enum.member?(hello_caps, kind_cap(kind))

  @doc """
  Mode for a link to a peer with `hello_caps`: as `mode/3`, but `"new"` falls back to `"old"` while the peer
  cannot read `kind` (c13 rule 5). Shadow stays: the old path still carries the traffic.
  """
  @spec link_mode(Store.store(), String.t(), String.t(), Enumerable.t() | nil) :: mode()
  def link_mode(store, kind, topic, hello_caps) do
    case mode(store, kind, topic) do
      "new" -> if topic_ready?(hello_caps, kind), do: "new", else: "old"
      m -> m
    end
  end
end
