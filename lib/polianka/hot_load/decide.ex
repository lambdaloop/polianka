defmodule Polianka.HotLoad.Decide do
  @moduledoc """
  Pure decision logic for scripts/hot-reload.sh + scripts/hot_load.exs (robustness.md item 4).

  Pre-load: `preload/1` refuses a module (restart instead) when loading it live is unsafe. Besides the old
  checks (application callback, supervisor, explicit @vsn change, old code still running) it compares the
  struct keys a changed module defines with the structs running processes hold in their state: a struct
  whose keys changed while live processes still carry the old shape crashes later with KeyError /
  BadStructError, so the load is refused unless the process module handles it in `code_change/3`.

  Post-load: `watch_verdict/2` reads what the node reported during the watch window (crash reports,
  Logger errors, /health) and says `:ok` or `{:restart, reasons}`. BadFunctionError/badfun (stale
  closures from the replaced module), KeyError/badkey/BadStructError (old state shapes), undef and
  FunctionClauseError in a reloaded module, a failed health probe, or too many errors restart the node.
  """

  @app_callback Polianka.Application
  @supervisors [:supervisor, Supervisor, DynamicSupervisor]
  @process [:gen_server, :gen_statem, GenServer, :gen_event]
  @max_errors 3

  @typedoc "What hot_load.exs gathers about one changed module (all plain data)."
  @type info :: %{
          required(:mod) => module,
          optional(:behaviours) => [atom],
          optional(:loaded?) => boolean,
          optional(:old_vsn) => term,
          optional(:new_vsn) => term,
          optional(:old_struct) => [atom] | nil,
          optional(:new_struct) => [atom] | nil,
          optional(:live_structs) => %{module => [{pid, module}]},
          optional(:code_change?) => [module],
          optional(:old_code_blocked?) => boolean
        }

  @doc "`{:ok, mod}` or `{:restart, reason}` for one changed module."
  def preload(%{mod: mod} = i) do
    bs = Map.get(i, :behaviours, [])
    loaded? = Map.get(i, :loaded?, false)
    old_vsn = i[:old_vsn]
    new_vsn = i[:new_vsn]

    cond do
      mod == @app_callback ->
        {:restart, "#{name(mod)}: application callback"}

      Enum.any?(bs, &(&1 in @supervisors)) ->
        {:restart, "#{name(mod)}: supervisor"}

      loaded? and old_vsn != new_vsn and Enum.any?(bs, &(&1 in @process)) and (explicit?(old_vsn) or explicit?(new_vsn)) ->
        {:restart, "#{name(mod)}: @vsn changed #{inspect(old_vsn)} -> #{inspect(new_vsn)} (state needs code_change)"}

      (r = struct_refusal(i)) != nil ->
        {:restart, r}

      loaded? and Map.get(i, :old_code_blocked?, false) ->
        {:restart, "#{name(mod)}: old code still running"}

      true ->
        {:ok, mod}
    end
  end

  @doc "All modules: `{:ok, mods}` or `{:restart, reasons}`."
  def preload_all(infos) do
    checks = Enum.map(infos, &preload/1)

    case for({:restart, r} <- checks, do: r) do
      [] -> {:ok, for({:ok, m} <- checks, do: m)}
      rs -> {:restart, rs}
    end
  end

  # struct keys changed and processes hold that struct: refuse unless every holder's module exports code_change/3
  defp struct_refusal(%{mod: mod} = i) do
    old = i[:old_struct]
    new = i[:new_struct]
    holders = Map.get(Map.get(i, :live_structs, %{}), mod, [])
    cc = Map.get(i, :code_change?, [])

    with true <- is_list(old) and struct_changed?(old, new),
         [_ | _] <- holders,
         [_ | _] = bad <- Enum.reject(holders, fn {_pid, owner} -> owner in cc end) do
      {added, removed} = key_diff(old, new || [])
      owners = bad |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.map_join(", ", &name/1)

      "#{name(mod)}: struct keys changed (+#{inspect(added)} -#{inspect(removed)}) while #{length(bad)} process(es) " <>
        "hold the old shape (#{owners}) and have no code_change/3"
    else
      _ -> nil
    end
  end

  @doc "True when the struct's key set differs (a removed struct counts as changed)."
  def struct_changed?(old, new) when is_list(old) and is_list(new), do: MapSet.new(old) != MapSet.new(new)
  def struct_changed?(old, nil) when is_list(old), do: true
  def struct_changed?(_, _), do: false

  def key_diff(old, new), do: {Enum.sort(new -- old), Enum.sort(old -- new)}

  @doc "Struct field names (without `__struct__`) from a `__struct__/0` map, or nil."
  def struct_keys(%{__struct__: _} = s), do: s |> Map.from_struct() |> Map.keys() |> Enum.sort()
  def struct_keys(_), do: nil

  @doc "Struct modules found in a process state, up to `depth` levels into maps, lists and tuples."
  def structs_in(term, depth \\ 3)
  def structs_in(_, d) when d < 0, do: MapSet.new()

  def structs_in(%{__struct__: m} = s, d) when is_atom(m),
    do: MapSet.put(structs_in(Map.from_struct(s), d - 1), m)

  def structs_in(m, d) when is_map(m),
    do: m |> Map.values() |> Enum.take(200) |> Enum.reduce(MapSet.new(), &MapSet.union(&2, structs_in(&1, d - 1)))

  def structs_in(l, d) when is_list(l),
    do: l |> proper_head(50) |> Enum.reduce(MapSet.new(), &MapSet.union(&2, structs_in(&1, d - 1)))

  def structs_in(t, d) when is_tuple(t) and tuple_size(t) <= 16, do: structs_in(Tuple.to_list(t), d)
  def structs_in(_, _), do: MapSet.new()

  # The first `n` elements of a list. `Enum.take/2` fails on an improper list (`[a, b | c]`), so stop at its tail.
  defp proper_head(l, n), do: proper_head(l, n, [])
  defp proper_head([h | t], n, acc) when n > 0, do: proper_head(t, n - 1, [h | acc])
  defp proper_head(_, _, acc), do: Enum.reverse(acc)

  @doc """
  Index `[{pid, owner_module, state}]` into `%{struct_mod => [{pid, owner}]}` for the structs in `of`.
  """
  def live_structs(procs, of) do
    of = MapSet.new(of)

    for {pid, owner, state} <- procs, s <- structs_in(state), s in of, reduce: %{} do
      acc -> Map.update(acc, s, [{pid, owner}], &[{pid, owner} | &1])
    end
  end

  # ---------------------------------------------------------------- post-load watch

  @doc """
  Classify one Logger/crash event `{level, text}` (text = formatted message plus crash reason).
  `:fatal` restarts at once, `:error` counts toward the error budget, `:ignore` otherwise.
  """
  def classify({level, text}, mods \\ []) do
    t = to_string(text)

    cond do
      level not in [:error, :critical, :alert, :emergency] ->
        :ignore

      t =~ ~r/BadFunctionError|:badfun\b|\{:badfun,|bad function/ ->
        {:fatal, "stale closure (BadFunctionError)"}

      t =~ ~r/KeyError|:badkey\b|\{:badkey,|key .* not found/ ->
        {:fatal, "old state shape (KeyError)"}

      t =~ ~r/BadStructError|:badstruct|BadMapError|:badmap\b/ ->
        {:fatal, "old state shape (BadStruct/BadMap)"}

      mods != [] and t =~ ~r/UndefinedFunctionError|:undef\b|FunctionClauseError/ and
          Enum.any?(mods, &String.contains?(t, name(&1))) ->
        {:fatal, "reloaded module call failed (undef/function clause)"}

      true ->
        :error
    end
  end

  @doc """
  Verdict for the watch window. `events` is a list of `{level, text}`; `health` is `true`, `false` or
  `:unknown`. Returns `:ok` or `{:restart, reasons}`.
  """
  def watch_verdict(events, health, mods \\ [], max_errors \\ @max_errors) do
    cls = Enum.map(events, &classify(&1, mods))
    fatal = for({:fatal, r} <- cls, do: r) |> Enum.frequencies()
    errors = Enum.count(cls, &(&1 == :error))

    reasons =
      Enum.map(fatal, fn {r, n} -> "#{r} x#{n}" end) ++
        if(health == false, do: ["health check failed"], else: []) ++
        if(errors >= max_errors, do: ["#{errors} Logger errors since the load"], else: [])

    if reasons == [], do: :ok, else: {:restart, reasons}
  end

  defp explicit?(v), do: match?([n] when is_integer(n) and n < 1_000_000, v)
  defp name(m) when is_atom(m), do: m |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
  defp name(m), do: to_string(m)
end
