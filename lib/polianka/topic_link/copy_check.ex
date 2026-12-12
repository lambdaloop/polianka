defmodule Polianka.TopicLink.CopyCheck do
  @moduledoc """
  The hub's copy of a topic is a prefix of the node's home store (spec `CopyIsPrefix`): every row the hub holds
  for the topic, up to its last seq, is the node's row at that seq (same id), with no hole.

  The check compares digests: rows `(seq, id)` in blocks of #{4096} seqs, a block hash is sha256 over
  `"seq:id\\n"`, the topic hash is sha256 over the block hashes. Both sides digest `(0, upto]` where `upto` is the
  hub's last seq. Only differing blocks are compared row by row, then:

    * a hub row the node does not hold at that seq (other id, or no row): the hub copy diverged from there,
      `heal` moves the hub rows from that seq aside and the node resends (`Polianka.TopicLink.Hub.heal_from/3`);
    * a node row missing in the hub copy (a hole): the hub pulls the rows by seq (`copy_rows`) and the copy's owner
      fills them in place (`Polianka.TopicLink.Hub.fill/4`, `Replica.fill/3`, idempotent by seq); a row whose id
      the hub store holds in another topic cannot be filled and its block is recorded as explained (`check/1`).

  Pure over its environment so it is tested without a link: `env` is `%{store, topic, ask, heal}` plus options
  (`check/1`), `ask` is `fn q, args -> {:ok, map} | {:error, reason}` reaching the node's `answer/4`, `heal` is
  `fn seq -> :ok | error`.
  """

  alias Polianka.EventStore
  alias Polianka.EventStore.Reader
  alias Polianka.TopicLink.Replica

  require Logger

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
      [b, length(rows), hash(Enum.map(rows, fn [s, id] -> "#{s}:#{Replica.canonical_id(id, topic, s)}\n" end))]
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
      for [s, id] <- c,
          at[s] != Replica.canonical_id(id, topic, s),
          do: %{"prop" => "CopyFromHome", "seq" => s, "id" => id, "home" => at[s]}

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

    * `"same"`: the copy is a prefix (`count`, `hash`, `home_seq` = the node's head, `upto`), apart from the
      `explained` blocks (`held`: their holes, all node rows whose id the hub store holds in another topic);
    * `"healed"`: the copy diverged at `from_seq`, the hub rows from there were set aside (the node resends);
    * `"filled"`: holes `seqs` were filled from the node (`held`: holes that could not be, see below);
    * `"explained"`: the blocks compared this pass only hold held holes, more differing blocks remain;
    * with `repair: false` in `env` (shadow mode) nothing is healed: `"diverged"` (`from_seq`); with `fill: false`
      (default: `repair`) no hole is filled: `"holes"` (`seqs`).

  A hole whose node id the hub store holds in another topic (a `_cmd:` echo, `docs/topic-node.md`) cannot be filled
  (ids are unique per store): its block is recorded in `explained` as `[block, hub_hash, node_hash, held]` (hashes
  cut to 16 hex) and skipped while both its digests stay the same. The caller passes the last result's `explained`
  back in `env` (`explained`), so a long tail of such blocks is compared once, #{@max_blocks} blocks a pass.

  `env`: `store`, `topic`, `ask`, `heal`, optional `repair` (default true), `fill`, `explained`, and `put`
  (`fn events -> {:ok, filled_seqs, not_filled} | {:error, reason}`, the hub copy owner's write: `Hub.fill/4`;
  default `Replica.fill/3` on `store`). `{:error, reason}` when the node is not reachable or the store fails.
  After `healed`/`filled`/`explained` the next check confirms.
  """
  def check(%{store: store, topic: topic, ask: ask0} = env) do
    ask = asker(ask0)
    repair = Map.get(env, :repair, true)

    env =
      env
      |> Map.merge(%{ask: ask, repair: repair})
      |> Map.put_new(:fill, repair)
      |> Map.put_new(:explained, [])
      |> Map.put_new_lazy(:put, fn -> &Replica.fill(store, topic, &1) end)

    with {:ok, upto} <- head(store, topic),
         {:ok, mine} <- sums(store, topic, upto),
         {:ok, theirs} <- ask.("copy_sum", %{"upto" => upto}) do
      if mine["hash"] == theirs["hash"] and mine["count"] == theirs["count"] do
        {:ok, same(mine, theirs, [])}
      else
        {open, kept} = split_explained(differing(mine["blocks"], theirs["blocks"]), env.explained)
        if open == [], do: {:ok, same(mine, theirs, kept)}, else: compare(env, upto, open, kept)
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

  defp same(mine, theirs, explained) do
    base = %{
      "state" => "same",
      "count" => mine["count"],
      "hash" => mine["hash"],
      "upto" => mine["upto"],
      "home_seq" => theirs["head"]
    }

    if explained == [], do: base, else: Map.merge(base, explained_data(explained))
  end

  defp explained_data(explained),
    do: %{"explained" => explained, "held" => explained |> Enum.map(&List.last/1) |> Enum.sum()}

  # differing blocks as `{b, hub_hash, node_hash}` (nil hash: that side lacks the block)
  defp differing(mine, theirs) do
    index = fn blocks -> Map.new(blocks, fn [b, n, h] -> {b, {n, h}} end) end
    {m, t} = {index.(mine), index.(theirs)}
    hash = fn side, b -> with {_n, h} <- Map.get(side, b), do: String.slice(h, 0, 16) end

    (Map.keys(m) ++ Map.keys(t))
    |> Enum.uniq()
    |> Enum.filter(&(Map.get(m, &1) != Map.get(t, &1)))
    |> Enum.sort()
    |> Enum.map(&{&1, hash.(m, &1), hash.(t, &1)})
  end

  # a block explained before with the same digests on both sides needs no new look
  defp split_explained(blocks, explained) do
    known = Map.new(for [b, h, n, held] <- explained, do: {{b, h, n}, held})

    {open, kept} = Enum.split_with(blocks, &(not Map.has_key?(known, &1)))
    {open, Enum.map(kept, fn {b, h, n} = k -> [b, h, n, known[k]] end)}
  end

  defp compare(env, upto, open, kept) do
    {now, later} = Enum.split(open, @max_blocks)

    now
    |> Enum.reduce_while({:ok, nil, [], []}, fn {b, _, _} = blk, {:ok, nil, missing, expl} ->
      case block_diff(env, b, upto) do
        {:ok, nil, more} -> {:cont, explain(env, blk, more, missing, expl)}
        # everything from the first wrong row is replaced by heal: later blocks do not matter
        {:ok, seq, _more} -> {:halt, {:ok, seq, missing, expl}}
        e -> {:halt, e}
      end
    end)
    |> case do
      {:ok, nil, [], []} ->
        {:error, "digests differ but no row does (the copy moved during the check)"}

      # only held holes this pass: the next pass skips these blocks and looks at the rest (or finds the copy same)
      {:ok, nil, [], expl} ->
        {:ok, Map.merge(%{"state" => "explained", "open" => length(later)}, explained_data(kept ++ expl))}

      {:ok, nil, missing, expl} ->
        fill(env, Enum.take(missing, @max_fill), kept ++ expl)

      {:ok, seq, _, _} ->
        heal(env, seq, upto)

      e ->
        e
    end
  end

  # the holes of one block (`[seq, id]`): those whose id the hub store holds elsewhere cannot be filled; a block with
  # only those is explained, the others are to fill
  defp explain(%{store: store}, {b, h, n}, holes, missing, expl) do
    held = held_ids(store, Enum.map(holes, &List.last/1))
    fillable = Enum.reject(holes, fn [_s, id] -> MapSet.member?(held, id) end)

    cond do
      holes == [] -> {:ok, nil, missing, expl}
      fillable == [] -> {:ok, nil, missing, expl ++ [[b, h, n, length(holes)]]}
      true -> {:ok, nil, missing ++ fillable, expl}
    end
  end

  defp held_ids(_store, []), do: MapSet.new()

  defp held_ids(store, ids) do
    ids
    |> Enum.chunk_every(500)
    |> Enum.reduce(MapSet.new(), fn chunk, acc ->
      marks = Enum.map_join(1..length(chunk), ",", &"?#{&1}")

      case EventStore.pool_read(store, "SELECT id FROM events WHERE id IN (#{marks})", chunk, @timeout) do
        {:ok, rows} -> Enum.reduce(rows, acc, fn [id], a -> MapSet.put(a, id) end)
        e -> raise "copy check: held ids read failed: #{inspect(e)}"
      end
    end)
  end

  defp block_diff(%{store: store, topic: topic, ask: ask}, b, upto) do
    {from, to} = {b * @block, min((b + 1) * @block, upto)}

    with {:ok, mine} <- rows(store, topic, from, to),
         {:ok, %{"rows" => theirs}} <- ask.("copy_ids", %{"from" => from, "to" => to}) do
      compare_rows(mine, theirs, topic)
    else
      {:ok, other} -> {:error, "bad copy_ids answer: #{inspect(other, limit: 5)}"}
      e -> e
    end
  end

  # the first hub row the node does not have at that seq, and the node's rows (`[seq, id]`) the hub lacks
  defp compare_rows(mine, theirs, topic) do
    node = Map.new(theirs, fn [s, id] -> {s, id} end)
    hub = Map.new(mine, fn [s, id] -> {s, id} end)
    # a hub row re-keyed to a taken id (see Replica.rekey_taken/3) is the node's row at its seq
    wrong = Enum.find(mine, fn [s, id] -> node[s] != Replica.canonical_id(id, topic, s) end)
    missing = for [s, _] = row <- theirs, not Map.has_key?(hub, s), do: row
    {:ok, wrong && hd(wrong), missing}
  end

  # `repair: false` (shadow mode): report what a repair would do, change nothing. `extra`: hub rows from the first
  # wrong one that the home lacks at their seq (CopyFromHome). Shadow mode counts them as they are; a heal counts
  # them again after it (`Hub.heal_from/3` sets the rows aside before it answers), checked against the home's ids
  # over the same `copy_ids` ask, so a heal that did not take keeps the monitor nonzero. `set_aside`: the count
  # before the heal.
  defp heal(%{repair: false} = env, seq, upto),
    do: {:ok, %{"state" => "diverged", "from_seq" => seq, "extra" => extra(env, seq, upto)}}

  defp heal(%{heal: heal} = env, seq, upto) do
    log_divergence(env, seq, upto)
    before = extra(env, seq, upto)

    case heal.(seq) do
      :ok -> healed(env, seq, upto, before)
      {:ok, _} -> healed(env, seq, upto, before)
      e -> {:error, "heal from #{seq} failed: #{inspect(e)}"}
    end
  end

  # the hub rows (`[seq, id]`) whose id is not the node's at their seq, re-keyed ids counted as the node's
  defp unmatched(mine, theirs, topic) do
    home = Map.new(theirs, fn [s, id] -> {s, id} end)
    Enum.count(mine, fn [s, id] -> home[s] != Replica.canonical_id(id, topic, s) end)
  end

  # both ids at the diverging seq, before the heal moves anything: the line that says what the copies disagree on
  defp log_divergence(%{store: store, topic: topic, ask: ask}, seq, upto) do
    hub =
      case rows(store, topic, seq - 1, seq) do
        {:ok, [[^seq, id]]} -> id
        _ -> nil
      end

    node =
      case ask.("copy_ids", %{"from" => seq - 1, "to" => seq}) do
        {:ok, %{"rows" => [[^seq, id]]}} -> id
        _ -> nil
      end

    Logger.warning(
      "topic link #{topic}: copy check diverged at seq #{seq}: hub holds #{inspect(hub)}, node holds #{inspect(node)}; checked up to #{upto}"
    )
  end

  defp healed(env, seq, upto, before) do
    with {:ok, left} <- left(env, seq, upto),
         do: {:ok, %{"state" => "healed", "from_seq" => seq, "extra" => left, "set_aside" => before}}
  end

  defp extra(%{store: store, topic: topic}, seq, upto) do
    case rows(store, topic, seq - 1, upto) do
      {:ok, rows} -> length(rows)
      e -> raise "copy check: extra rows read failed: #{inspect(e)}"
    end
  end

  # the hub rows from `seq` whose id is not the home's at that seq, block by block over the `copy_ids` ask
  defp left(%{store: store, topic: topic, ask: ask}, seq, upto) do
    Enum.reduce_while(div(seq - 1, @block)..div(max(upto, seq) - 1, @block)//1, {:ok, 0}, fn b, {:ok, n} ->
      {from, to} = {max(b * @block, seq - 1), min((b + 1) * @block, upto)}

      with {:ok, mine} <- rows(store, topic, from, to),
           {:ok, %{"rows" => theirs}} <- ask.("copy_ids", %{"from" => from, "to" => to}) do
        {:cont, {:ok, n + unmatched(mine, theirs, topic)}}
      else
        e -> {:halt, {:error, "copy check: rows left after heal unread: #{inspect(e, limit: 5)}"}}
      end
    end)
  end

  @doc """
  Rows of the hub copy of `topic` that repeat a seq or an id (NoDupRows): 0 by construction (the events table's
  UNIQUE(topic, seq) and UNIQUE(id)), counted so the monitor reads a checked zero.
  """
  def dups(store, topic) do
    sql = "SELECT COUNT(*) - COUNT(DISTINCT seq), COUNT(*) - COUNT(DISTINCT id) FROM events WHERE topic = ?1"

    case EventStore.pool_read(store, sql, [topic], @timeout) do
      {:ok, [[a, b]]} -> {:ok, a + b}
      e -> {:error, e}
    end
  end

  defp fill(%{fill: false}, rows, expl),
    do: {:ok, with_explained(%{"state" => "holes", "seqs" => Enum.map(rows, &hd/1)}, expl)}

  # pull the missing rows by seq from the node, the hub copy's owner writes them (idempotent by seq)
  defp fill(%{ask: ask, put: put}, rows, expl) do
    with {:ok, %{"events" => evs}} when is_list(evs) <- ask.("copy_rows", %{"seqs" => Enum.map(rows, &hd/1)}),
         {:ok, filled, not_filled} <- put.(evs) do
      # a row the node holds under an id the hub has elsewhere since the check: next pass explains its block
      r = %{"state" => "filled", "seqs" => filled, "not_filled" => Enum.map(not_filled, & &1["seq"])}
      {:ok, with_explained(r, expl)}
    else
      {:ok, other} -> {:error, "bad copy_rows answer: #{inspect(other, limit: 5)}"}
      {:error, e} -> {:error, "fill failed: #{inspect(e, limit: 5)}"}
    end
  end

  defp with_explained(r, []), do: r
  defp with_explained(r, expl), do: Map.merge(r, explained_data(expl))
end
