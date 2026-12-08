defmodule Polianka.Records.Rules do
  @moduledoc """
  The write rules of the records store, pure (no I/O): given an op, the writer, the time and a way to look up
  current records, return the records to write or a rejection. `Polianka.Records.Sql` runs it inside the store's
  write transaction, so a check and its write are atomic.

  Ops (`writer` is passed alongside, never taken from the op):

    * `{:want, kind, id, fields}` (fields: `topic`, `owner`, `data` (replaces), `merge` (merged into
      the current data), `deadline_ms`, `expect`): create or change the wanted half. Only a decider of the kind (rule 1). Version goes up by one; `expect: v` makes it a compare-and-set.
      A record that is ending cannot be changed back.
    * `{:end, kind, id, reason}`: mark wanted `ending` (rule 8). Every open request whose `parent` is this record is
      closed `cancelled` with the reason, in the same write.
    * `{:see, kind, id, fields}` (fields: `seen_version`, `state`, `reason`, `data`): write the seen half. Only the
      record's owner; `seen_version` may not pass the wanted version nor go back; a reason is required (rule 2, 3).
    * `{:request, kind, id, fields}` (fields: `topic`, `owner`, `parent`, `data`, `deadline_ms`): create a request
      in state `new` (rule 7). The same sender repeating it is a no-op; a parent that is ending makes it
      `cancelled` at once.
    * `{:advance, kind, id, state, fields}` (fields: `reason`, `data`): move a request. The owner may make any forward
      move (and `running -> running` to record a step, rule 10); the sender may only cancel. A final state never
      changes; writing the same final state again is a no-op.
    * `{:forget, kind, id, half}`: delete a final request, or the wanted+seen of an ending record whose owner has
      written seen state `"gone"`.
    * `{:copy, %Record{}}` (lane G, records over the topic link): store a record read from another store as it is
      (writer, version, state kept; seq is local). Only a writer `copy:<source>`. A copy that is not newer than the
      local record (by version, then seen version, then update time) writes nothing.
  """

  alias Polianka.Records.{Kinds, Record}

  @type lookup :: (String.t(), String.t(), String.t() -> Record.t() | nil)
  @type children :: (String.t() -> [Record.t()])
  @type result :: {:ok, [Record.t() | {:delete, String.t(), String.t(), String.t()}]} | {:error, term()}

  # a non-final state may be written again by its owner (a note in data, such as the runner's crash count)
  @forward %{
    "new" => ~w(new accepted running done failed cancelled),
    "accepted" => ~w(accepted running done failed cancelled),
    "running" => ~w(running done failed cancelled)
  }

  @spec check(tuple(), String.t(), integer(), lookup(), children()) :: result()
  def check(op, writer, now, lookup, children \\ fn _ -> [] end)

  def check({:want, kind, id, f}, writer, now, lookup, _children) do
    cur = lookup.(kind, id, "wanted")

    with :ok <- known(kind, :wanted),
         :ok <- allow(Kinds.decider?(kind, writer), :not_decider),
         :ok <- expect(cur, f[:expect]),
         :ok <- allow(not Record.ending?(cur), :ending),
         owner = f[:owner] || (cur && cur.owner),
         :ok <- allow(is_binary(owner) and Kinds.owner_role?(kind, owner), :bad_owner) do
      base = cur || %Record{kind: kind, id: id, half: "wanted"}

      r = %{
        base
        | topic: f[:topic] || base.topic,
          owner: owner,
          writer: writer,
          version: base.version + 1,
          state: "active",
          data: want_data(f, base.data),
          deadline_ms: Map.get(f, :deadline_ms, base.deadline_ms),
          reason: f[:reason],
          updated_ms: now
      }

      with {:ok, r} <- Record.validate(r), do: {:ok, [r]}
    end
  end

  def check({:end, kind, id, reason}, writer, now, lookup, children) do
    cur = lookup.(kind, id, "wanted")

    cond do
      cur == nil ->
        {:error, :not_found}

      not Kinds.decider?(kind, writer) ->
        {:error, :not_decider}

      Record.ending?(cur) ->
        {:ok, []}

      true ->
        r = %{cur | state: "ending", version: cur.version + 1, writer: writer, reason: reason, updated_ms: now}
        why = "cancelled: " <> (reason || "#{kind} ending")

        cancels =
          for c <- children.(Record.ref(cur)),
              c.half == "request",
              not Record.final?(c),
              do: %{c | state: "cancelled", reason: why, updated_ms: now}

        {:ok, [r | cancels]}
    end
  end

  def check({:see, kind, id, f}, writer, now, lookup, _children) do
    want = lookup.(kind, id, "wanted")
    cur = lookup.(kind, id, "seen")
    sv = f[:seen_version]

    with :ok <- known(kind, :wanted),
         :ok <- allow(want != nil, :no_wanted),
         :ok <- allow(writer == want.owner, :not_owner),
         :ok <- allow(is_integer(sv) and sv >= 0 and sv <= want.version, :seen_ahead_of_wanted),
         :ok <- allow(cur == nil or sv >= cur.seen_version, :seen_went_back),
         :ok <- allow(is_binary(f[:reason]) and f[:reason] != "", :seen_without_reason) do
      r = %Record{
        kind: kind,
        id: id,
        half: "seen",
        topic: want.topic,
        owner: want.owner,
        writer: writer,
        version: sv,
        seen_version: sv,
        state: f[:state] || "ok",
        parent: nil,
        data: f[:data] || %{},
        reason: f[:reason],
        updated_ms: now
      }

      {:ok, [r]}
    end
  end

  def check({:request, kind, id, f}, writer, now, lookup, _children) do
    cur = lookup.(kind, id, "request")
    parent = f[:parent] && lookup_ref(f[:parent], lookup)

    cond do
      known(kind, :request) != :ok ->
        known(kind, :request)

      cur != nil and cur.writer == writer ->
        {:ok, []}

      cur != nil ->
        {:error, :id_taken}

      not Kinds.decider?(kind, writer) ->
        {:error, :not_sender}

      not (is_binary(f[:owner]) and Kinds.owner_role?(kind, f[:owner])) ->
        {:error, :bad_owner}

      true ->
        new_request(kind, id, stamp_parent(f, parent), writer, now, Record.ending?(parent))
    end
  end

  def check({:advance, kind, id, state, f}, writer, now, lookup, _children) do
    cur = lookup.(kind, id, "request")

    cond do
      cur == nil ->
        {:error, :not_found}

      Record.final?(cur) and cur.state == state ->
        {:ok, []}

      Record.final?(cur) ->
        {:error, {:final, cur.state}}

      state not in Map.get(@forward, cur.state, []) ->
        {:error, {:bad_move, cur.state, state}}

      writer != cur.owner and not (writer == cur.writer and state == "cancelled") ->
        {:error, :not_owner}

      true ->
        data = if Map.has_key?(f, :data), do: Map.merge(cur.data, f[:data]), else: cur.data

        {:ok,
         [
           %{
             cur
             | state: state,
               version: cur.version + 1,
               reason: f[:reason] || cur.reason,
               data: data,
               updated_ms: now
           }
         ]}
    end
  end

  def check({:forget, kind, id, "request"}, writer, _now, lookup, _children) do
    case lookup.(kind, id, "request") do
      nil -> {:ok, []}
      %{writer: w, owner: o} = r when writer in [w, o] -> forget_final(r)
      _ -> {:error, :not_owner}
    end
  end

  def check({:forget, kind, id, "wanted"}, writer, _now, lookup, _children) do
    want = lookup.(kind, id, "wanted")
    seen = lookup.(kind, id, "seen")

    cond do
      want == nil -> {:ok, []}
      not Kinds.decider?(kind, writer) -> {:error, :not_decider}
      not Record.ending?(want) -> {:error, :not_ending}
      seen == nil or seen.state != "gone" or seen.seen_version < want.version -> {:error, :owner_not_done}
      true -> {:ok, [{:delete, kind, id, "wanted"}, {:delete, kind, id, "seen"}]}
    end
  end

  def check({:copy, %Record{} = r}, "copy:" <> _, _now, lookup, _children) do
    cur = lookup.(r.kind, r.id, r.half)

    cond do
      Kinds.get(r.kind) == nil -> {:error, {:unknown_kind, r.kind}}
      cur != nil and not newer?(r, cur) -> {:ok, []}
      true -> with {:ok, r} <- Record.validate(r), do: {:ok, [r]}
    end
  end

  def check({:copy, _}, _writer, _now, _lookup, _children), do: {:error, :not_copier}

  def check(op, _writer, _now, _lookup, _children), do: {:error, {:bad_op, op}}

  defp newer?(a, b),
    do: {a.version, a.seen_version || 0, a.updated_ms || 0} > {b.version, b.seen_version || 0, b.updated_ms || 0}

  # Rule 8: a request under an ending parent is cancelled at once, never run. A closed topic can reopen, so a
  # request records the parent version it was filed under (`parent_v`); the home's close cancels only requests
  # filed under an older version, never one filed after a reopen whose open copy has not arrived yet.
  defp stamp_parent(f, nil), do: f
  defp stamp_parent(f, parent), do: Map.put(f, :data, Map.put(f[:data] || %{}, "parent_v", parent.version))

  defp new_request(kind, id, f, writer, now, ending?) do
    r = %Record{
      kind: kind,
      id: id,
      half: "request",
      topic: f[:topic],
      owner: f[:owner],
      writer: writer,
      version: 1,
      state: if(ending?, do: "cancelled", else: "new"),
      parent: f[:parent],
      data: f[:data] || %{},
      reason: if(ending?, do: "cancelled: #{f[:parent]} ending", else: f[:reason]),
      deadline_ms: f[:deadline_ms],
      updated_ms: now
    }

    with {:ok, r} <- Record.validate(r), do: {:ok, [r]}
  end

  defp forget_final(r) do
    if Record.final?(r), do: {:ok, [{:delete, r.kind, r.id, "request"}]}, else: {:error, :not_final}
  end

  defp lookup_ref(ref, lookup) do
    case String.split(ref, ":", parts: 2) do
      [k, id] -> lookup.(k, id, "wanted")
      _ -> nil
    end
  end

  defp known(kind, shape) do
    case Kinds.get(kind) do
      nil -> {:error, {:unknown_kind, kind}}
      %{shape: ^shape} -> :ok
      _ -> {:error, {:wrong_shape, kind}}
    end
  end

  defp expect(_cur, nil), do: :ok
  defp expect(nil, 0), do: :ok
  defp expect(%{version: v}, v), do: :ok
  defp expect(cur, _), do: {:error, {:conflict, (cur && cur.version) || 0}}

  defp allow(true, _), do: :ok
  defp allow(_, reason), do: {:error, reason}
  defp want_data(%{merge: m}, cur) when is_map(m), do: Map.merge(cur || %{}, m)
  defp want_data(f, cur), do: Map.get(f, :data, cur)
end
