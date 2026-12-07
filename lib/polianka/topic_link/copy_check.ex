defmodule Polianka.TopicLink.CopyCheck do
  @moduledoc """
  The hub's copy of a topic is a prefix of the node's home store (spec `CopyIsPrefix`): every row the hub holds
  for the topic, up to its last seq, is the node's row at that seq (same id), with no hole.

  The check compares digests: rows `(seq, id)` in blocks of #{4096} seqs, a block hash is sha256 over
  `"seq:id\\n"`, the topic hash is sha256 over the block hashes. Both sides digest `(0, upto]` where `upto` is the
  hub's last seq. Only differing blocks are compared row by row, then:

    * a hub row the node does not hold at that seq (other id, or no row): the hub copy diverged from there,
      `heal` moves the hub rows from that seq aside and the node resends (`Polianka.TopicLink.Hub.heal_from/3`);
    * a node row missing in the hub copy (a hole): the node sends the rows and the hub fills them in place
      (`EventStore.append_raw/5` `fill: true`); a row whose id the hub store holds elsewhere is not repairable
      here and reported (`degraded`).

  Pure over its environment so it is tested without a link: `env` is `%{store, topic, ask, heal}`, `ask` is
  `fn q, args -> {:ok, map} | {:error, reason}` reaching the node's `answer/4`, `heal` is `fn seq -> :ok | error`.
  """

  alias Polianka.EventStore
  alias Polianka.EventStore.Reader

  @block 4096
  @timeout 30_000
  # differing blocks compared per pass, and rows filled per pass: the next pass continues
  @max_blocks 8
  @max_fill 500

  @doc "Rows per digest block."
  def block, do: @block

  # ---- digests (both sides) ----

  @doc ~s(The digest of `topic` over seqs `(0, upto]`: `%{"upto", "count", "hash", "blocks" => [[b, count, hash]]}`.)
  def sums(store, topic, upto) when is_integer(upto) and upto >= 0 do
    blocks =
      if upto == 0,
        do: [],
        else: for(b <- 0..div(upto - 1, @block), do: block_sum(store, topic, b, upto))

    if Enum.any?(blocks, &match?({:error, _}, &1)) do
      Enum.find(blocks, &match?({:error, _}, &1))
    else
      blocks = Enum.reject(blocks, fn [_b, n, _h] -> n == 0 end)

      {:ok,
       %{
         "upto" => upto,
         "count" => Enum.sum(Enum.map(blocks, &Enum.at(&1, 1))),
         "hash" => hash(Enum.map(blocks, &Enum.at(&1, 2))),
         "blocks" => blocks
       }}
    end
  end

  defp block_sum(store, topic, b, upto) do
    with {:ok, rows} <- rows(store, topic, b * @block, min((b + 1) * @block, upto)) do
      [b, length(rows), hash(Enum.map(rows, fn [s, id] -> "#{s}:#{id}\n" end))]
    end
  end

  @doc "`[[seq, id]]` of `topic` in `(from, to]`, by seq."
  def rows(store, topic, from, to) do
    EventStore.pool_read(
      store,
      "SELECT seq, id FROM events WHERE topic = ?1 AND seq > ?2 AND seq <= ?3 ORDER BY seq",
      [topic, from, to],
      @timeout
    )
  end

  defp hash(parts), do: :crypto.hash(:sha256, parts) |> Base.encode16(case: :lower)

  @doc """
  Monitor of the copy properties (recs.qnt CopyFromHome, CopyIsPrefix; NoDupRows is held by the events table's
  UNIQUE(topic, seq) and UNIQUE(id)) over two local stores: `[]` when the hub copy of `topic` is the home's rows
  1..n, else `[%{"prop", "seq", ...}]`. Reads both topics whole: for tests and small topics; live checks use the
  `copy_check` record.
  """
  def violations(home, hub, topic) do
    {:ok, h} = rows(home, topic, 0, 1_000_000_000_000)
    {:ok, c} = rows(hub, topic, 0, 1_000_000_000_000)
    at = Map.new(h, fn [s, id] -> {s, id} end)

    from_home =
      for [s, id] <- c, at[s] != id, do: %{"prop" => "CopyFromHome", "seq" => s, "id" => id, "home" => at[s]}

    prefix =
      c
      |> Enum.with_index(1)
      |> Enum.reject(fn {[s, _], i} -> s == i end)
      |> Enum.take(1)
      |> Enum.map(fn {[s, _], i} -> %{"prop" => "CopyIsPrefix", "seq" => s, "want" => i} end)

    from_home ++ prefix
  end

  @doc "The topic's last seq (0 when empty)."
  def head(store, topic) do
    case Reader.last_seq(store, topic) do
      n when is_integer(n) -> {:ok, n}
      e -> {:error, e}
    end
  end

  # ---- node side ----

  @doc """
  The node answers the hub's questions about its home store: `copy_sum` (`upto`), `copy_ids` (`from`, `to`, one
  block) and `copy_rows` (`seqs`, full events as the link streams them).
  """
  def answer(store, topic, "copy_sum", %{"upto" => upto}) when is_integer(upto) do
    with {:ok, head} <- head(store, topic),
         {:ok, s} <- sums(store, topic, upto),
         do: {:ok, Map.put(s, "head", head)}
  end

  def answer(store, topic, "copy_ids", %{"from" => from, "to" => to})
      when is_integer(from) and is_integer(to) and to - from <= @block do
    with {:ok, rows} <- rows(store, topic, from, to), do: {:ok, %{"rows" => rows}}
  end

  def answer(store, topic, "copy_rows", %{"seqs" => seqs}) when is_list(seqs) and length(seqs) <= @max_fill do
    seqs
    |> Enum.filter(&is_integer/1)
    |> Enum.sort()
    |> Enum.dedup()
    |> runs()
    |> Enum.reduce_while({:ok, []}, fn {first, n}, {:ok, acc} ->
      case EventStore.read(store, topic, first - 1, n) do
        {:ok, evs} -> {:cont, {:ok, acc ++ Enum.filter(evs, &(&1["seq"] in first..(first + n - 1)))}}
        e -> {:halt, {:error, inspect(e)}}
      end
    end)
    |> case do
      {:ok, evs} -> {:ok, %{"events" => evs}}
      e -> e
    end
  end

  # lane M: the hub reads this node's shadow counters (`Polianka.Records.Migrate.shadow_report/3`)
  def answer(_store, topic, "records_shadow", args), do: Polianka.Records.Migrate.answer_shadow(topic, args)

  def answer(store, topic, "records_" <> _ = q, args),
    do: Polianka.TopicLink.RecordsCopy.answer(store, topic, q, args)

  def answer(_store, _topic, q, _args), do: {:error, "unknown question #{inspect(q)}"}

  defp runs(seqs) do
    seqs
    |> Enum.chunk_while(
      nil,
      fn
        s, nil -> {:cont, {s, 1}}
        s, {f, n} when s == f + n -> {:cont, {f, n + 1}}
        s, run -> {:cont, run, {s, 1}}
      end,
      fn
        nil -> {:cont, nil}
        run -> {:cont, run, nil}
      end
    )
  end

  # ---- hub side ----

  @doc """
  One check of the hub copy against the node. Results (`"state"`):

    * `"same"`: the copy is a prefix (`count`, `hash`, `home_seq` = the node's head, `upto`);
    * `"healed"`: the copy diverged at `from_seq`, the hub rows from there were set aside (the node resends);
    * `"filled"`: holes `seqs` were filled from the node;
    * `"degraded"`: holes that cannot be filled (`dups`: the id is held elsewhere in the hub store);
    * with `repair: false` in `env` (shadow mode) nothing changes: `"diverged"` (`from_seq`) or `"holes"` (`seqs`);

  or `{:error, reason}` (node not reachable, store error). After `healed`/`filled` the next check confirms.
  """
  def check(%{store: store, topic: topic, ask: ask0} = env) do
    ask = asker(ask0)
    env = %{env | ask: ask}

    with {:ok, upto} <- head(store, topic),
         {:ok, mine} <- sums(store, topic, upto),
         {:ok, theirs} <- ask.("copy_sum", %{"upto" => upto}) do
      if mine["hash"] == theirs["hash"] and mine["count"] == theirs["count"] do
        {:ok, same(mine, theirs)}
      else
        compare(env, upto, differing(mine["blocks"], theirs["blocks"]))
      end
    end
  end

  @doc """
  `ask` with its answers made uniform: `{:ok, map}` or `{:error, reason}`. A node without the ask cap
  (`Hub.ask/5` returns `:no_cap`) is `{:error, :no_cap}`, any other shape is a bad answer.
  """
  def asker(ask) do
    fn q, args ->
      case ask.(q, args) do
        {:ok, m} when is_map(m) -> {:ok, m}
        {:error, e} -> {:error, e}
        :no_cap -> {:error, :no_cap}
        other -> {:error, "bad #{q} answer: #{inspect(other, limit: 5)}"}
      end
    end
  end

  defp same(mine, theirs),
    do: %{
      "state" => "same",
      "count" => mine["count"],
      "hash" => mine["hash"],
      "upto" => mine["upto"],
      "home_seq" => theirs["head"]
    }

  # block numbers whose digest differs (or that one side lacks)
  defp differing(mine, theirs) do
    index = fn blocks -> Map.new(blocks, fn [b, n, h] -> {b, {n, h}} end) end
    {m, t} = {index.(mine), index.(theirs)}

    (Map.keys(m) ++ Map.keys(t))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(m, &1) != Map.get(t, &1)))
    |> Enum.sort()
  end

  defp compare(env, upto, blocks) do
    blocks
    |> Enum.take(@max_blocks)
    |> Enum.reduce_while({:ok, nil, []}, fn b, {:ok, wrong, missing} ->
      case block_diff(env, b, upto) do
        {:ok, nil, more} -> {:cont, {:ok, wrong, missing ++ more}}
        # everything from the first wrong row is replaced by heal: later blocks do not matter
        {:ok, seq, more} -> {:halt, {:ok, seq, missing ++ more}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, nil, []} -> {:error, "digests differ but no row does (the copy moved during the check)"}
      {:ok, nil, missing} -> fill(env, Enum.take(missing, @max_fill))
      {:ok, seq, _} -> heal(env, seq)
      e -> e
    end
  end

  defp block_diff(%{store: store, topic: topic, ask: ask}, b, upto) do
    {from, to} = {b * @block, min((b + 1) * @block, upto)}

    with {:ok, mine} <- rows(store, topic, from, to),
         {:ok, %{"rows" => theirs}} <- ask.("copy_ids", %{"from" => from, "to" => to}) do
      compare_rows(mine, theirs)
    else
      {:ok, other} -> {:error, "bad copy_ids answer: #{inspect(other, limit: 5)}"}
      e -> e
    end
  end

  # the first hub row the node does not have at that seq, and the node's seqs the hub lacks
  defp compare_rows(mine, theirs) do
    node = Map.new(theirs, fn [s, id] -> {s, id} end)
    hub = Map.new(mine, fn [s, id] -> {s, id} end)
    wrong = Enum.find(mine, fn [s, id] -> node[s] != id end)
    missing = for [s, _] <- theirs, not Map.has_key?(hub, s), do: s
    {:ok, wrong && hd(wrong), missing}
  end

  # `repair: false` (shadow mode): report what a repair would do, change nothing
  defp heal(%{repair: false}, seq), do: {:ok, %{"state" => "diverged", "from_seq" => seq}}

  defp heal(%{heal: heal}, seq) do
    case heal.(seq) do
      :ok -> {:ok, %{"state" => "healed", "from_seq" => seq}}
      {:ok, _} -> {:ok, %{"state" => "healed", "from_seq" => seq}}
      e -> {:error, "heal from #{seq} failed: #{inspect(e)}"}
    end
  end

  defp fill(%{repair: false}, seqs), do: {:ok, %{"state" => "holes", "seqs" => seqs}}

  defp fill(%{store: store, topic: topic, ask: ask}, seqs) do
    case ask.("copy_rows", %{"seqs" => seqs}) do
      {:ok, %{"events" => evs}} -> put_rows(store, topic, evs)
      {:ok, other} -> {:error, "bad copy_rows answer: #{inspect(other, limit: 5)}"}
      e -> e
    end
  end

  defp put_rows(store, topic, evs) do
    evs = Enum.map(evs, &(&1 |> Map.drop(["rowid", "enc"]) |> Map.put("topic", topic)))

    case EventStore.append_raw(store, evs, [], @timeout, fill: true) do
      {:ok, got} ->
        # the store keeps an id once: an id it holds elsewhere comes back with that other seq, nothing is filled
        dups = for {ev, s} <- Enum.zip(evs, got), s != ev["seq"], do: dup(store, ev)
        filled = for {ev, s} <- Enum.zip(evs, got), s == ev["seq"], do: s
        if filled != [], do: EventStore.announce_stored(topic, Enum.filter(evs, &(&1["seq"] in filled)))

        if dups == [],
          do: {:ok, %{"state" => "filled", "seqs" => filled}},
          else: {:ok, %{"state" => "degraded", "seqs" => filled, "dups" => dups}}

      e ->
        {:error, "fill failed: #{inspect(e)}"}
    end
  end

  defp dup(store, ev) do
    held =
      case EventStore.pool_read(store, "SELECT topic, seq FROM events WHERE id = ?1", [ev["id"]], @timeout) do
        {:ok, [[t, s]]} -> %{"topic" => t, "seq" => s}
        _ -> nil
      end

    %{"seq" => ev["seq"], "id" => ev["id"], "held" => held}
  end
end
