# Evaluated inside the running node by scripts/hot-reload.sh (via `bin/polianka rpc`).
# Binding: new_ebin (charlist dir of the new release's polianka ebin), mods (list of module name strings
# whose .beam changed or is new), apply (true loads, false only checks).
# Returns {:ok, loaded} | {:restart, reasons}. Refuses (restart instead) when a change is unsafe to load live:
#   - the application callback module or a supervisor (the tree shape lives in running processes)
#   - a process module whose @vsn changed (its state needs code_change; a restart rebuilds it)
#   - old code still running from a previous load (soft_purge fails)
new_ebin = Keyword.fetch!(binding(), :new_ebin)
mods = Keyword.fetch!(binding(), :mods)
apply? = Keyword.fetch!(binding(), :apply)

beam = fn m -> Path.join(to_string(new_ebin), m <> ".beam") end

attrs_new = fn m ->
  {:ok, {_, [attributes: a]}} = :beam_lib.chunks(String.to_charlist(beam.(m)), [:attributes])
  a
end

behaviours = fn a -> Keyword.get_values(a, :behaviour) |> List.flatten() end
process_behaviours = [:gen_server, :gen_statem, GenServer, :gen_event]
# an explicit @vsn is a small integer; without one the compiler sets the module md5 (changes every build)
explicit = fn v -> match?([n] when is_integer(n) and n < 1_000_000, v) end

checks =
  for m <- mods do
    mod = String.to_atom(m)
    a = attrs_new.(m)
    bs = behaviours.(a)
    loaded? = :code.is_loaded(mod) != false

    old_vsn = if loaded?, do: Keyword.get(mod.module_info(:attributes), :vsn), else: nil
    new_vsn = Keyword.get(a, :vsn)

    cond do
      mod == Polianka.Application -> {:restart, "#{m}: application callback"}
      Enum.any?(bs, &(&1 in [:supervisor, Supervisor, DynamicSupervisor])) -> {:restart, "#{m}: supervisor"}
      loaded? and old_vsn != new_vsn and Enum.any?(bs, &(&1 in process_behaviours)) and
          (explicit.(old_vsn) or explicit.(new_vsn)) ->
        {:restart, "#{m}: @vsn changed #{inspect(old_vsn)} -> #{inspect(new_vsn)} (state needs code_change)"}
      loaded? and :erlang.check_old_code(mod) and not :code.soft_purge(mod) -> {:restart, "#{m}: old code still running"}
      true -> {:ok, mod}
    end
  end

case for({:restart, r} <- checks, do: r) do
  [] ->
    mods_ok = for {:ok, mod} <- checks, do: mod

    if apply? do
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

      {:ok, loaded}
    else
      {:ok, mods_ok}
    end

  reasons ->
    {:restart, reasons}
end
