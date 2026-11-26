defmodule Polianka.Flags do
  @moduledoc """
  Per-topic behaviour switches for running an old and a new path side by side.

  State lives in `:persistent_term` under `{Polianka.Flags, flag}` as `%{default: bool, topics: MapSet}`.
  A topic in `topics` gets `not default`. `set/3` also appends a `flag.changed` event to the
  `_flags` topic so a restart (`load/0`) knows the state again.

  Every flag a step introduces is listed in `@flags` with its owner step and the date it must be gone by.
  """
  alias Polianka.EventStore

  @topic "_flags"
  @store EventStore

  # [{flag, %{default: bool, owner_step: "NN", remove_by: ~D[...]}}]; later steps add entries here
  # :compaction off = dry run (logs what the storage compaction would delete); on = applies it
  @flags [
    compaction: %{default: false, owner_step: "22", remove_by: ~D[2027-02-28]},
    # :status_dedupe on = EventStore skips a session.status equal to the node's previous status (step 22)
    # :payload_zstd on = EventStore stores payloads over 1 KB as zstd blobs, column enc = 'z' (step 22)
    payload_zstd: %{default: false, owner_step: "22", remove_by: ~D[2027-02-28]},
    status_dedupe: %{default: false, owner_step: "22", remove_by: ~D[2027-02-28]},
    runtime_async_io: %{default: false, owner_step: "03", remove_by: ~D[2027-01-31]},
    # :tools_per_topic off = global ToolHandler; on = tools run inside the topic's Topic.Server
    tools_per_topic: %{default: false, owner_step: "05", remove_by: ~D[2027-01-31]},
    # :command_log on = commands are delivered by Commands.Dispatch with retry (off = today's single attempt)
    command_log: %{default: true, owner_step: "06", remove_by: ~D[2027-02-28]},
    # :message_status on = bubbles read their state from the message_status projection (Polianka.Bubble)
    message_status: %{default: false, owner_step: "07", remove_by: ~D[2027-01-31]},
    # :topic_edge on = a topic's commands run in its own Edge.TopicEdge serializer (step 10)
    topic_edge: %{default: false, owner_step: "10", remove_by: ~D[2027-03-31]},
    # :session_table on = the runtime mirrors every session row put into Edge.SessionTable and checks parity (step 10)
    session_table: %{default: false, owner_step: "10", remove_by: ~D[2027-03-31]},
    # :read_tables on = Topic.Server mirrors its projection rows into Topic.Tables (shadow, step 11)
    read_tables: %{default: false, owner_step: "11", remove_by: ~D[2027-02-28]},
    # :ets_reads on = page reads (Topic.rows/slim_rows/row) are served from Topic.Tables (needs :read_tables)
    ets_reads: %{default: false, owner_step: "11", remove_by: ~D[2027-02-28]}
    ets_reads: %{default: false, owner_step: "11", remove_by: ~D[2027-02-28]},
    # :persist_<kind>_db on (topic "_persist") = Persist also writes that kind to edge_state.db and reads from it (step 15)
    persist_broker_grants_db: %{default: false, owner_step: "15", remove_by: ~D[2027-03-31]},
    persist_project_roots_db: %{default: false, owner_step: "15", remove_by: ~D[2027-03-31]},
    persist_broker_request_db: %{default: false, owner_step: "15", remove_by: ~D[2027-03-31]},
    persist_root_state_db: %{default: false, owner_step: "15", remove_by: ~D[2027-03-31]},
    persist_actions_state_db: %{default: false, owner_step: "15", remove_by: ~D[2027-03-31]},
    access_record: %{default: false, owner_step: "13", remove_by: ~D[2027-01-31]}
  ]

  @doc "The flag registry (known flags with owner step and removal date)."
  def registry, do: Map.new(@flags)

  @doc "Events topic that carries `flag.changed`."
  def topic, do: @topic

  @doc "Is `flag` on for `topic`? A topic listed for the flag gets the opposite of the default."
  @spec on?(String.t() | nil, atom) :: boolean
  def on?(topic, flag) do
    %{default: default, topics: topics} = term(flag)
    if MapSet.member?(topics, topic), do: not default, else: default
  end

  @doc "Turn `flag` on or off for `topic` and record it. `:ok` or `{:error, reason}`."
  @spec set(atom, String.t(), boolean, atom | pid) :: :ok | {:error, term}
  def set(flag, topic, on, store \\ @store) when is_atom(flag) and is_binary(topic) and is_boolean(on) do
    ev = %{"type" => "flag.changed", "class" => "behavior", "origin" => "core", "ts" => DateTime.to_iso8601(DateTime.utc_now()),
           "payload" => %{"flag" => Atom.to_string(flag), "topic" => topic, "on" => on}}

    with {:ok, _} <- EventStore.append(store, @topic, [ev]) do
      put(flag, topic, on)
      :ok
    end
  end

  @doc "Fold the latest `flag.changed` per flag and topic from the store. Run at boot."
  @spec load(atom | pid) :: :ok | {:error, term}
  def load(store \\ @store) do
    with :ok <- EventStore.await_ready(store), do: fold(store)
  end

  defp fold(store) do
    parent = self()
    ref = make_ref()

    # the stream callback runs in this process, in event order: later events win in `drain/2`
    res =
      EventStore.Reader.stream(store, @topic, fn
        %{"type" => "flag.changed", "payload" => %{"flag" => f, "topic" => t, "on" => on}} when is_binary(f) and is_binary(t) ->
          send(parent, {ref, f, t, on})

        _ ->
          :ok
      end)

    folded = drain(ref, %{})
    for {{f, t}, on} <- folded, flag = known_atom(f), do: put(flag, t, on)
    res
  end

  @doc "Every known flag with its default and the topics where it is flipped (for /settings)."
  @spec all() :: [%{flag: atom, default: boolean, topics: [String.t()], owner_step: String.t(), remove_by: Date.t()}]
  def all do
    for {flag, meta} <- @flags do
      %{topics: topics} = term(flag)
      %{flag: flag, default: meta.default, topics: Enum.sort(topics), owner_step: meta.owner_step, remove_by: meta.remove_by}
    end
    |> Enum.sort_by(& &1.flag)
  end

  @doc "Flags of `flags` whose `remove_by` is before `today`."
  @spec expired(%{atom => map}, Date.t()) :: [atom]
  def expired(flags \\ registry(), today \\ Date.utc_today()) do
    for {flag, %{remove_by: d}} <- flags, Date.compare(today, d) == :gt, do: flag
  end

  defp term(flag) do
    case :persistent_term.get({__MODULE__, flag}, nil) do
      nil -> %{default: default(flag), topics: MapSet.new()}
      t -> t
    end
  end

  defp default(flag), do: match?(%{default: true}, Map.get(registry(), flag))

  defp put(flag, topic, on) do
    %{default: d, topics: ts} = term(flag)
    ts = if on == d, do: MapSet.delete(ts, topic), else: MapSet.put(ts, topic)
    :persistent_term.put({__MODULE__, flag}, %{default: d, topics: ts})
  end

  defp drain(ref, acc) do
    receive do
      {^ref, f, t, on} -> drain(ref, Map.put(acc, {f, t}, on))
    after
      0 -> acc
    end
  end

  # flag names come from our own events, only atoms that already exist are accepted
  defp known_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end
end
