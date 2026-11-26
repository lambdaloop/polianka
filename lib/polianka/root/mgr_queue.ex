defmodule Polianka.Root.MgrQueue do
  @moduledoc """
  Manager delivery queue (port of runtime/mgrqueue.ts), pure: state is a struct, every op takes `now` (ms)
  and returns the new state. Sending is a caller fun `send.(batch)` that may raise; persistence and timers
  belong to the caller (save `pending`/`inflight` after each op, re-arm from `next_due/2`).
  Items are string-keyed maps: "key","kind","at"(ISO),"needs","line","item".
  """
  alias Polianka.Root.Text

  defstruct group_wait_ms: 0, pending: [], inflight: []

  @type t :: %__MODULE__{
          group_wait_ms: non_neg_integer(),
          pending: [map()],
          inflight: [map()]
        }

  def new(opts \\ []),
    do: %__MODULE__{
      group_wait_ms: opts[:group_wait_ms] || 0,
      pending: opts[:pending] || [],
      inflight: opts[:inflight] || []
    }

  @doc "After loading a previous process's state: unconfirmed batches go out again."
  def start(q), do: if(q.inflight != [], do: requeue(%{q | inflight: []}, q.inflight), else: q)

  def add(q, it), do: %{q | pending: Enum.reject(q.pending, &(&1["key"] == it["key"])) ++ [it]}

  def drop(q, key) do
    p = Enum.reject(q.pending, &(&1["key"] == key))
    {length(p) != length(q.pending), %{q | pending: p}}
  end

  @doc "When the group window of the oldest pending item ends (ms), or nil."
  def next_due(%{pending: []}, _now), do: nil
  def next_due(q, now), do: due_at(q, now)

  # H13: what needs the manager does not sit out the whole grouping window (only a short one, so a burst still batches)
  @needs_wait_ms 10_000
  defp due_at(q, dflt) do
    all = oldest(q, dflt) + q.group_wait_ms

    case Enum.filter(q.pending, & &1["needs"]) do
      [] ->
        all

      needs ->
        min(
          all,
          (needs |> Enum.map(&(Text.parse_iso_ms(&1["at"]) || dflt)) |> Enum.min()) +
            min(q.group_wait_ms, @needs_wait_ms)
        )
    end
  end

  defp oldest(q, dflt), do: q.pending |> Enum.map(&(Text.parse_iso_ms(&1["at"]) || dflt)) |> Enum.min()

  @doc "opts: now, ready (bool), send (fun batch -> any, may raise), force, id. Returns {sent?, q}."
  def flush(q, opts) do
    now = opts[:now]

    cond do
      q.pending == [] ->
        {false, q}

      !opts[:force] and q.group_wait_ms > 0 and due_at(q, 0) > now ->
        {false, q}

      !Keyword.get(opts, :ready, true) ->
        {false, q}

      true ->
        id = opts[:id] || "mq_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
        batch = %{"id" => id, "sent_at" => Text.iso(now), "items" => q.pending}
        q2 = %{q | pending: [], inflight: q.inflight ++ [batch]}

        try do
          (opts[:send] || fn _ -> :ok end).(%{"id" => id, "items" => batch["items"]})
          {true, q2}
        catch
          # raise, throw or exit: the batch goes back to pending (TS: "send failed; kept")
          _kind, _reason -> {false, requeue(%{q2 | inflight: q.inflight}, [batch])}
        end
    end
  end

  @doc "An asynchronous send of batch `id` failed: take it out of flight and put its items back (newer same-key items win)."
  def unsend(q, id) do
    case Enum.split_with(q.inflight, &(&1["id"] == id)) do
      {[], _} -> {false, q}
      {bs, rest} -> {true, requeue(%{q | inflight: rest}, bs)}
    end
  end

  @doc """
  The command log gave up on batch `id` (dead or expired). Its items go back to pending once, marked "failed";
  a batch holding an item that already failed once is dropped for good. Returns `{:retry | :dead, q}`.
  """
  def fail(q, id) do
    case Enum.split_with(q.inflight, &(&1["id"] == id)) do
      {[], _} ->
        {:dead, q}

      {bs, rest} ->
        if Enum.any?(bs, fn b -> Enum.any?(b["items"], &(&1["failed"] == true)) end) do
          {:dead, %{q | inflight: rest}}
        else
          marked = for b <- bs, do: %{b | "items" => Enum.map(b["items"], &Map.put(&1, "failed", true))}
          {:retry, requeue(%{q | inflight: rest}, marked)}
        end
    end
  end

  def confirm(q, id) do
    f = Enum.reject(q.inflight, &(&1["id"] == id))
    {length(f) != length(q.inflight), %{q | inflight: f}}
  end

  @doc "Put the items of `batches` back into pending in arrival order (newer same-key items win)."
  def requeue(q, batches) do
    keys = MapSet.new(q.pending, & &1["key"])
    back = batches |> Enum.flat_map(& &1["items"]) |> Enum.reject(&MapSet.member?(keys, &1["key"]))
    %{q | pending: Enum.sort_by(back ++ q.pending, &(Text.parse_iso_ms(&1["at"]) || 0))}
  end

  @doc "The one message the manager gets (see `Polianka.Root.Batch`)."
  defdelegate digest_text(items), to: Polianka.Root.Batch
end
