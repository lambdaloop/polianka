defmodule Polianka.Test.QuintReplay do
  @moduledoc """
  Trace replay (spec c13 "Trace replay", c14 contract 0.6): replays a Quint trace against the records store and
  compares the store with the model state after every step.

  Traces are ITF JSON as written by `quint run --mbt --out-itf=FILE` (`--n-traces=N` writes one file per trace).
  `--mbt` adds the variables `mbt::actionTaken` (the action name) and `mbt::nondetPicks` (its nondeterministic
  choices, `%{name => value}` with an Option per pick) to every state; the driver needs them.

  A lane describes its model with a mapping:

      %{
        # action name -> fn step -> [{writer, op}] (ops of Polianka.Records.Rules, applied in order, each its own
        # write) or {:expect_error, [{writer, op}]} when the model says the store must refuse
        actions: %{"decide" => fn step -> [{"lili", {:want, "session_settings", "s1", %{owner: "node:t1"}}}] end},
        # model state -> the invariant-relevant fields, as plain terms
        project: fn state -> %{want_v: state["wantV"]} end,
        # store context -> the same fields read from the store
        observe: fn ctx -> %{want_v: version(ctx.store, "session_settings", "s1")} end
      }

  `step` is `%{index, action, picks, prev, next, ctx}`: `prev`/`next` are the decoded model states (string keys
  as in the model; ints, maps, sets and tuples decoded), `picks` the decoded nondet picks (`nil` for `None`).
  An action missing from `actions` fails the replay unless the mapping has `unknown: :skip`.

  `run/3` returns `:ok` or `{:error, %{index, action, ...}}` naming the first step where the store and the model
  disagree or an op went the wrong way. The toy model and its mapping are `test/records/fixtures/toy_records.qnt`
  and `test/records/quint_replay_test.exs`.
  """

  alias Polianka.Records.{Record, Store}

  @action "mbt::actionTaken"
  @picks "mbt::nondetPicks"

  @doc "Load an ITF file: the list of decoded states (each a map of variable name to value)."
  def load!(path), do: path |> File.read!() |> JSON.decode!() |> states()

  @doc "Decoded states of a parsed ITF document."
  def states(%{"states" => states}), do: Enum.map(states, &(&1 |> Map.delete("#meta") |> decode()))

  @doc "Decode one ITF value: `#bigint`, `#map`, `#set`, `#tup` and Option variants (`Some(v)` -> v, `None` -> nil)."
  def decode(%{"#bigint" => s}), do: String.to_integer(s)
  def decode(%{"#map" => pairs}), do: Map.new(pairs, fn [k, v] -> {decode(k), decode(v)} end)
  def decode(%{"#set" => items}), do: MapSet.new(items, &decode/1)
  def decode(%{"#tup" => items}), do: items |> Enum.map(&decode/1) |> List.to_tuple()
  def decode(%{"tag" => "Some", "value" => v}), do: decode(v)
  def decode(%{"tag" => "None"}), do: nil
  def decode(%{"tag" => tag, "value" => v}), do: %{"tag" => tag, "value" => decode(v)}
  def decode(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, decode(v)} end)
  def decode(l) when is_list(l), do: Enum.map(l, &decode/1)
  def decode(x), do: x

  @doc """
  Replay `trace` (a path or a list of decoded states) with `mapping` against `ctx` (a map holding at least
  `:store`). The first state is checked as is; its `init` action, if mapped, runs first.
  """
  def run(trace, mapping, ctx) when is_binary(trace), do: run(load!(trace), mapping, ctx)

  def run(states, mapping, ctx) when is_list(states) do
    [nil | states]
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {[prev, next], i}, :ok ->
      st = %{index: i, action: next[@action], picks: next[@picks] || %{}, prev: prev, next: next, ctx: ctx}

      case step(st, mapping) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp step(%{action: action} = st, mapping) do
    case Map.fetch(Map.get(mapping, :actions, %{}), action) do
      {:ok, fun} -> with :ok <- apply_ops(fun.(st), st), do: compare(st, mapping)
      :error when st.index == 0 or action == nil -> compare(st, mapping)
      :error -> if mapping[:unknown] == :skip, do: compare(st, mapping), else: fail(st, %{reason: :unmapped_action})
    end
  end

  defp apply_ops({:expect_error, ops}, st) do
    Enum.reduce_while(ops, :ok, fn {writer, op}, :ok ->
      case Store.write(st.ctx.store, writer, [op]) do
        {:error, _} -> {:cont, :ok}
        {:ok, recs} -> {:halt, fail(st, %{reason: :store_accepted, op: op, writer: writer, written: recs})}
      end
    end)
  end

  defp apply_ops(ops, st) when is_list(ops) do
    Enum.reduce_while(ops, :ok, fn {writer, op}, :ok ->
      case Store.write(st.ctx.store, writer, [op]) do
        {:ok, _} -> {:cont, :ok}
        {:error, e} -> {:halt, fail(st, %{reason: :store_refused, op: op, writer: writer, error: e})}
      end
    end)
  end

  defp compare(st, mapping) do
    expected = mapping.project.(st.next)
    actual = mapping.observe.(st.ctx)
    if expected == actual, do: :ok, else: fail(st, %{reason: :mismatch, expected: expected, actual: actual})
  end

  defp fail(st, info), do: {:error, Map.merge(%{index: st.index, action: st.action}, info)}

  @doc """
  The corpus gate (c14 section 3 item 3): replay every trace under the directory named by env var `env`
  (`*.itf.json` there and in its scenario subdirectories) with `fun` (path -> `:ok` | `{:error, info}`), without
  stopping at the first mismatch. Prints the count per scenario (prefixed with `label`, the driver) and returns
  the failures as `[{path, info}]`. `QUINT_LIMIT=N` takes the first N traces per scenario; `QUINT_FAILURES=FILE`
  appends the failures there.
  """
  def corpus(label, env, fun) do
    dir = System.get_env(env) || raise "set #{env} to a directory of itf.json traces or of scenario directories"
    limit = String.to_integer(System.get_env("QUINT_LIMIT") || "1000000")

    groups =
      (Path.wildcard(Path.join(dir, "*.itf.json")) ++ Path.wildcard(Path.join(dir, "*/*.itf.json")))
      |> Enum.group_by(&(&1 |> Path.dirname() |> Path.basename()))
      |> Enum.map(fn {scen, files} -> {scen, files |> Enum.sort() |> Enum.take(limit)} end)
      |> Enum.sort()

    if groups == [], do: raise("no itf.json traces under #{dir}")

    failures =
      Enum.flat_map(groups, fn {scen, files} ->
        bad = for f <- files, (r = replay_one(fun, f)) != :ok, do: {f, r}
        IO.puts("#{inspect(label)} #{scen}: #{length(files)} traces, #{length(bad)} mismatches")
        bad
      end)

    if out = System.get_env("QUINT_FAILURES"),
      do: File.write!(out, inspect({label, failures}, pretty: true, limit: :infinity) <> "\n", [:append])

    failures
  end

  # a raise in one trace (an assert in a driver step) is that trace's failure, the corpus goes on
  defp replay_one(fun, f) do
    fun.(f)
  rescue
    e -> {:error, %{reason: :raised, error: Exception.format(:error, e, __STACKTRACE__)}}
  end

  # Store readers for `observe` functions.

  @doc "Wanted version of a record (0 when absent)."
  def wanted_version(store, kind, id) do
    case Store.get(store, kind, id, "wanted") do
      %Record{version: v} -> v
      nil -> 0
    end
  end

  @doc "Seen version of a record (nil when absent)."
  def seen_version(store, kind, id) do
    case Store.get(store, kind, id, "seen") do
      %Record{seen_version: v} -> v
      nil -> nil
    end
  end

  @doc "True when the wanted half is ending."
  def ending?(store, kind, id), do: Record.ending?(Store.get(store, kind, id, "wanted"))

  @doc "State of a request (nil when absent)."
  def request_state(store, kind, id) do
    case Store.get(store, kind, id, "request") do
      %Record{state: s} -> s
      nil -> nil
    end
  end
end
