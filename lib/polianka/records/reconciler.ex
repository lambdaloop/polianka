defmodule Polianka.Records.Reconciler do
  @moduledoc """
  The behaviour every lane's reconciler implements (spec c10 rules 2 to 6, c14 day-0 contract). A reconciler is the
  owner of one or more record kinds: it compares what a record says should be true with the real world, acts on the
  difference, and writes back what it saw. `Polianka.Records.Runner` drives it (hints, cursor pulls, changed-first
  queue, in-flight memory, retries and quarantine); the reconciler only describes one pass over one key.

  One pass (rule 3, one loop shape), run by the runner for a key `{kind, id}`:

    1. `fetch(key, state)` reads the real world for that key (`{:ok, actual}`), never the store.
    2. `reconcile(item, actual, state)` decides and acts. `item` is the store's current view: `%{wanted: r, seen: r}`
       (`Polianka.Records.Store.pair/3`) for a wanted kind, or the request `Polianka.Records.Record` for a request
       kind. A wanted record in state `"ending"` (rule 8) is cleaned up here and answered with seen state `"gone"`.
    3. `finish(item, result, ctx)` writes the result: the seen half for a wanted kind, or the request's next state.
       The default (`use Polianka.Records.Reconciler`) is `write_result/3`; override only to add writes.

  Results of `reconcile/3`:

    * `{:ok, reason}` or `{:ok, reason, data}`: the world now matches the wanted version: seen `"ok"` at that version.
    * `{:seen, state, reason, data}`: seen with an explicit state (`"gone"` after ending cleanup, `"degraded"` ...).
    * `{:error, reason}`: acting failed for this version: seen `"error"` at that version, with the reason (rule 2,
      a failure is still an observation; callers check `state` as well as `caught_up?/1`).
    * `{:pending, reason, data}`: an action was started and is not visible yet (rule 5). Seen `"pending"` keeps the
      previous `seen_version`, so a waiter does not take it as caught up; `data` is the reconciler's note (for
      example `%{"started" => op_id}`) that it finds in `item.seen` on the next pass and must not start twice. The
      runner re-runs pending keys after `pending_ms`.
    * `{:advance, state, reason}` or `{:advance, state, reason, data}`: move a request (rule 7, 10: `data` merges
      into the request, so a multi-step job stores its step there and resumes from it).
    * `:unchanged`: nothing to write (rule 4: an up-to-date record costs one local read). For a wanted record that is
      not yet caught up, `write_result/3` still writes seen `"ok"` with reason `"unchanged"`.

  Seen writes always carry a reason (rule 2) and a `seen_version` taken from the wanted record the pass read, so
  they never pass the wanted version (rule 3; the store rejects anything else).
  """

  alias Polianka.Records.{Record, Store}

  @type key :: {kind :: String.t(), id :: String.t()}
  @type pair :: %{wanted: Record.t() | nil, seen: Record.t() | nil}
  @type item :: pair() | Record.t()
  @type data :: map()
  @type result ::
          {:ok, String.t()}
          | {:ok, String.t(), data()}
          | {:seen, String.t(), String.t(), data()}
          | {:error, String.t()}
          | {:pending, String.t(), data()}
          | {:advance, String.t(), String.t()}
          | {:advance, String.t(), String.t(), data()}
          | :unchanged
  @typedoc "What `finish/3` gets besides the item: the store and the owner identity to write as."
  @type ctx :: %{store: Store.store(), writer: String.t(), key: key()}

  @doc "Read the real world for one key. Raising or exiting counts as a crash of this key."
  @callback fetch(key(), state :: term()) :: {:ok, actual :: term()} | {:error, String.t()}

  @doc "Compare and act; return what to record. A `{:error, _}` from `fetch/2` arrives as `actual`."
  @callback reconcile(item(), actual :: term() | {:error, String.t()}, state :: term()) :: result()

  @doc "Write the result (seen half or request move). Defaults to `write_result/3`."
  @callback finish(item(), result(), ctx()) :: {:ok, term()} | {:error, term()}

  @doc "Keys for the periodic full sweep. Optional: the runner lists the owned records in the store instead."
  @callback keys(state :: term()) :: [key()]

  @optional_callbacks keys: 1

  defmacro __using__(_opts) do
    quote do
      @behaviour Polianka.Records.Reconciler

      @impl Polianka.Records.Reconciler
      def finish(item, result, ctx), do: Polianka.Records.Reconciler.write_result(item, result, ctx)

      defoverridable finish: 3
    end
  end

  # Store rejections that mean "someone newer already answered" or "the record is gone", not a broken pass.
  @benign [:no_wanted, :seen_went_back, :not_found, {:final, "done"}, {:final, "failed"}, {:final, "cancelled"}]

  @doc "True for a write rejection that a pass may ignore (the record was forgotten or a newer pass wrote first)."
  def benign?({:error, {_i, why}}), do: why in @benign
  def benign?(_), do: false

  @doc """
  Default `finish/3`: turn a `reconcile/3` result into one store write as `ctx.writer`. Returns `{:ok, record}`,
  `{:ok, :unchanged}` or the store's `{:error, _}`. An identical seen record is not rewritten (rule 4).
  """
  @spec write_result(item(), result(), ctx()) :: {:ok, term()} | {:error, term()}
  def write_result(item, result, ctx)

  def write_result(%Record{half: "request"}, :unchanged, _ctx), do: {:ok, :unchanged}

  def write_result(%Record{half: "request"} = r, {:advance, state, reason}, ctx),
    do: write_result(r, {:advance, state, reason, nil}, ctx)

  def write_result(%Record{half: "request"} = r, {:advance, state, reason, data}, ctx) do
    fields = if data, do: %{reason: reason, data: data}, else: %{reason: reason}
    Store.advance(ctx.store, ctx.writer, r.kind, r.id, state, fields)
  end

  def write_result(%Record{half: "request"} = r, {:error, reason}, ctx),
    do: Store.advance(ctx.store, ctx.writer, r.kind, r.id, "failed", %{reason: reason})

  def write_result(%Record{half: "request"}, other, _ctx), do: {:error, {:bad_result, other}}

  def write_result(%{wanted: nil}, _result, _ctx), do: {:ok, :unchanged}

  def write_result(%{wanted: w} = pair, result, ctx) do
    case seen_fields(pair, result) do
      nil -> {:ok, :unchanged}
      {:error, _} = e -> e
      f -> if same?(pair.seen, f), do: {:ok, :unchanged}, else: Store.see(ctx.store, ctx.writer, w.kind, w.id, f)
    end
  end

  defp seen_fields(%{wanted: w, seen: s} = pair, :unchanged),
    do:
      if(Store.caught_up?(pair) or (s && s.state == "pending"),
        do: nil,
        else: fields(w.version, "ok", "unchanged", %{})
      )

  defp seen_fields(%{wanted: w}, {:ok, reason}), do: fields(w.version, "ok", reason, %{})
  defp seen_fields(%{wanted: w}, {:ok, reason, data}), do: fields(w.version, "ok", reason, data)
  defp seen_fields(%{wanted: w}, {:seen, state, reason, data}), do: fields(w.version, state, reason, data)
  defp seen_fields(%{wanted: w}, {:error, reason}), do: fields(w.version, "error", reason, %{})

  defp seen_fields(%{seen: s}, {:pending, reason, data}),
    do: fields((s && s.seen_version) || 0, "pending", reason, data)

  defp seen_fields(_pair, other), do: {:error, {:bad_result, other}}

  defp fields(sv, state, reason, data),
    do: %{seen_version: sv, state: state, reason: reason_text(reason), data: data || %{}}

  defp reason_text(r) when is_binary(r) and r != "", do: r
  defp reason_text(r), do: inspect(r)

  defp same?(nil, _f), do: false

  defp same?(s, f),
    do: s.seen_version == f.seen_version and s.state == f.state and s.reason == f.reason and s.data == f.data
end
