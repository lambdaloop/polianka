# Evaluated inside the running node by scripts/hot-reload.sh (via `bin/polianka rpc`).
# Binding: new_ebin (charlist dir of the new release's polianka ebin), mods (list of module name strings
# whose .beam changed or is new), apply (true loads, false only checks), new_structs (see below), watch_s (seconds of post-load watch, 0 = none).
# Returns {:ok, loaded} | {:restart, reasons}. The decision is Polianka.HotLoad.Decide.preload/1 (pure, unit tested).
# Refuses (restart instead) when a change is unsafe to load live:
#   - the application callback module or a supervisor (the tree shape lives in running processes)
#   - a process module whose @vsn changed (its state needs code_change; a restart rebuilds it)
#   - a struct whose keys changed while running processes hold it in their state, unless the holding
#     process module exports code_change/3 (then it is called via :sys.change_code after the load)
#   - old code still running from a previous load (soft_purge fails)
# After a load it starts Polianka.HotLoad.Watch (Logger/crash report watch) for watch_s seconds; the script polls it.
new_ebin = Keyword.fetch!(binding(), :new_ebin)
mods = Keyword.fetch!(binding(), :mods)
apply? = Keyword.fetch!(binding(), :apply)
watch_s = Keyword.get(binding(), :watch_s, 0)

beam = fn m -> Path.join(to_string(new_ebin), m <> ".beam") end

# The decision modules come from the NEW release (they may not exist in the running one yet). A check (apply false)
# loads only the ones the node lacks, so it changes nothing in the running node. An applied load that fails after this
# point leaves the node half-loaded: topic_node/cli_socket.ex marks it, and it refuses applied loads until it restarts.
for m <- ["Elixir.Polianka.HotLoad.Decide", "Elixir.Polianka.HotLoad.Watch"], File.exists?(beam.(m)) do
  mod = String.to_atom(m)
  if (apply? and m in mods) or :code.is_loaded(mod) == false do
    :code.soft_purge(mod)
    {:ok, bin} = File.read(beam.(m))
    {:module, ^mod} = :code.load_binary(mod, String.to_charlist(beam.(m)), bin)
  end
end

alias Polianka.HotLoad.Decide

chunks = fn m ->
  {:ok, {_, [attributes: a]}} = :beam_lib.chunks(String.to_charlist(beam.(m)), [:attributes])
  a
end

# struct keys per changed module in the NEW release, computed by hot-reload.sh in a separate `bin/polianka eval`
# VM (release beams carry no debug_info): %{module => sorted keys}; a module missing from it defines no struct.
# nil (binding absent or the eval failed) = unknown, treated as unchanged.
new_structs = Keyword.get(binding(), :new_structs)

# processes of this application: their callback module and state (bounded :sys.get_state)
# Plain processes (tasks) never answer system messages, so each probe waits its full 500 ms. The probes
# run concurrently: the wait is paid once, not once per silent process, and each keeps the same bound.
candidates =
  for pid <- Process.list(),
      {:dictionary, d} <- [Process.info(pid, :dictionary) || {:dictionary, []}],
      {m, _, _} <- [Keyword.get(d, :"$initial_call")],
      is_atom(m),
      String.starts_with?(Atom.to_string(m), ["Elixir.Polianka", "Elixir.PoliankaWeb"]),
      do: {pid, m}

probe = fn pid ->
  try do
    :sys.get_state(pid, 500)
  catch
    _, _ -> :__no_state
  end
end

procs =
  candidates
  |> Task.async_stream(
    fn {pid, m} -> {pid, m, probe.(pid)} end,
    max_concurrency: max(length(candidates), 1),
    ordered: true,
    timeout: 2_000,
    on_timeout: :kill_task
  )
  |> Enum.flat_map(fn
    {:ok, {_pid, _m, :__no_state}} -> []
    {:ok, row} -> [row]
    _ -> []
  end)

require Logger

removed_exports = fn mod, loaded?, m ->
  hidden = [:module_info, :__info__, :__struct__, :__changeset__, :behaviour_info]

  with true <- loaded?,
       {:ok, {_, [exports: new]}} <- :beam_lib.chunks(String.to_charlist(beam.(m)), [:exports]) do
    for {f, a} = fa <- mod.module_info(:exports), f not in hidden, fa not in new, do: "#{f}/#{a}"
  else
    _ -> []
  end
end

infos =
  for m <- mods do
    mod = String.to_atom(m)
    a = chunks.(m)
    loaded? = :code.is_loaded(mod) != false
    old_struct = if loaded? and function_exported?(mod, :__struct__, 0), do: Decide.struct_keys(mod.__struct__()), else: nil
    new_struct = if is_map(new_structs), do: Map.get(new_structs, mod), else: old_struct
    live = if old_struct, do: Decide.live_structs(procs, [mod]), else: %{}
    owners = for {_, o} <- Map.get(live, mod, []), uniq: true, do: o

    %{
      mod: mod,
      behaviours: Keyword.get_values(a, :behaviour) |> List.flatten(),
      loaded?: loaded?,
      old_vsn: if(loaded?, do: Keyword.get(mod.module_info(:attributes), :vsn)),
      new_vsn: Keyword.get(a, :vsn),
      old_struct: old_struct,
      new_struct: new_struct,
      live_structs: live,
      # gen_server code_change/3, gen_statem code_change/4: :sys.change_code calls either
      code_change?: Enum.filter(owners, &(function_exported?(&1, :code_change, 3) or function_exported?(&1, :code_change, 4))),
      old_code_blocked?: loaded? and :erlang.check_old_code(mod) and not :code.soft_purge(mod),
      removed_exports: removed_exports.(mod, loaded?, m)
    }
  end

# Public functions the new beam no longer exports: code still running from the old release (a long task, an action
# runner) that calls one crashes with UndefinedFunctionError after the load. Logged so the deployer sees it, never refused.
for %{mod: mod, removed_exports: [_ | _] = gone} <- infos,
    do: Logger.warning("hot load: #{inspect(mod)} no longer exports #{inspect(gone)}")

case Decide.preload_all(infos) do
  {:ok, mods_ok} when apply? ->
    # point the app's code path (and priv_dir) at the new release, then load every changed module
    :code.replace_path(:polianka, new_ebin)

    loaded =
      for mod <- mods_ok do
        file = String.to_charlist(beam.(Atom.to_string(mod)))
        {:ok, bin} = File.read(file)
        :code.soft_purge(mod)
        {:module, ^mod} = :code.load_binary(mod, file, bin)
        mod
      end

    # structs that changed under processes whose module has code_change/3 or /4: migrate their state now
    for %{mod: mod, old_struct: o, new_struct: n, live_structs: live, code_change?: cc} <- infos,
        Decide.struct_changed?(o, n),
        {pid, owner} <- Map.get(live, mod, []),
        owner in cc do
      try do
        :sys.suspend(pid, 2_000)
        :sys.change_code(pid, owner, :hot_load, {:struct_changed, mod}, 5_000)
      catch
        _, _ -> :ok
      after
        try do :sys.resume(pid, 2_000) catch _, _ -> :ok end
      end
    end

    if watch_s > 0 and function_exported?(Polianka.HotLoad.Watch, :start, 2),
      do: Polianka.HotLoad.Watch.start(watch_s, loaded)

    {:ok, loaded}

  other ->
    other
end
