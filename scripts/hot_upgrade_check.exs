# Run by scripts/hot_upgrade_check.sh inside the PREVIOUS build's tree: `mix run scripts/hot_upgrade_check.exs`
# (test env, library mode) and then starts the core supervisor of the previous release by hand: test config drops POLIANKA_ROLE.
# Env: HU_NEW_EBIN (ebin dir of the new build), HU_HOT_LOAD (path of scripts/hot_load.exs).
# Steps: start topics with state, record every Polianka process and its pid, load the new beams through the
# same hot_load.exs the live reload uses, then check that every process survived, still answers
# :sys.get_state, kept its struct shape (migrated by code_change), and a topic still takes an append.
# Exit 0 = the upgrade is live-loadable and the processes survived, 1 = it is not (the reasons are printed).
new_ebin = System.fetch_env!("HU_NEW_EBIN")
hot_load = System.fetch_env!("HU_HOT_LOAD")
old_ebin = Path.join(:code.lib_dir(:polianka), "ebin")

fail = fn msg ->
  IO.puts("hot_upgrade_check FAIL: #{msg}")
  System.halt(1)
end

# 1. live state in the previous release: the core role (event store, bus, topics) and two topics with ledger and report events
{:ok, _core} = Polianka.Core.Supervisor.start_link([])
topics = ["hu_check_a", "hu_check_b"]

for t <- topics do
  {:ok, _} = Polianka.Topic.ensure_started(t)

  {:ok, _} =
    Polianka.Topic.append(t, [
      %{"type" => "ledger.appended", "payload" => %{"entry" => %{"id" => "l1", "text" => "keep pages", "why" => nil}}},
      %{"type" => "report.updated", "payload" => %{}}
    ])
end

procs = fn ->
  for pid <- Process.list(),
      {:dictionary, d} <- [Process.info(pid, :dictionary) || {:dictionary, []}],
      {m, _, _} <- [Keyword.get(d, :"$initial_call")],
      is_atom(m),
      String.starts_with?(Atom.to_string(m), ["Elixir.Polianka", "Elixir.PoliankaWeb"]),
      state <- [(try do :sys.get_state(pid, 500) catch _, _ -> :__no_state end)],
      state != :__no_state,
      do: {pid, m, state}
end

before = procs.()
if before == [], do: fail.("no stateful Polianka process found in the previous release")
IO.puts("previous release up: #{length(before)} stateful processes, #{length(topics)} topics")

for {_, m, st} <- before do
  IO.puts("  #{inspect(m)}: " <> if(is_map(st) and Map.has_key?(st, :__struct__), do: "struct #{inspect(st.__struct__)}", else: "plain state"))
end

# 2. changed modules, the new release's struct keys (separate VM, as hot-reload.sh does)
# A beam is changed when its code or attributes differ. Raw bytes would differ for every module: the two trees are
# compiled in different directories and the compile info chunk embeds the source path.
sig = fn path ->
  case :beam_lib.chunks(String.to_charlist(path), [:attributes], [:allow_missing_chunks]) do
    {:ok, {_, [attributes: a]}} -> {:beam_lib.md5(String.to_charlist(path)), a}
    _ -> nil
  end
end

mods =
  for f <- File.ls!(new_ebin),
      String.ends_with?(f, ".beam"),
      sig.(Path.join(new_ebin, f)) != (if File.exists?(Path.join(old_ebin, f)), do: sig.(Path.join(old_ebin, f))),
      do: Path.rootname(f)

IO.puts("changed modules: #{length(mods)}")

list = Enum.map_join(mods, ",", &inspect/1)

{out, 0} =
  System.cmd("elixir", [
    "-pa", new_ebin, "-e",
    "IO.inspect(Map.new(for m <- [#{list}], mod = String.to_atom(m), Code.ensure_loaded?(mod), function_exported?(mod, :__struct__, 0), do: {mod, mod.__struct__() |> Map.from_struct() |> Map.keys() |> Enum.sort()}), limit: :infinity, width: :infinity)"
  ])

{new_structs, _} = out |> String.trim() |> String.split("\n") |> List.last() |> Code.eval_string()

# 3. the live load, exactly as the reload script does it
{result, _} =
  Code.eval_string(File.read!(hot_load),
    new_ebin: String.to_charlist(new_ebin),
    mods: mods,
    apply: true,
    new_structs: new_structs,
    watch_s: 0
  )

case result do
  {:ok, loaded} -> IO.puts("loaded #{length(loaded)} modules live")
  {:restart, reasons} -> fail.("hot reload would fall back to a node restart: #{inspect(reasons, limit: 20)}")
  other -> fail.("unexpected hot load result #{inspect(other)}")
end

# 4. survival and state shape
after_procs = procs.()
after_by_pid = Map.new(after_procs, fn {pid, m, s} -> {pid, {m, s}} end)

for {pid, m, old_state} <- before do
  case after_by_pid[pid] do
    nil -> fail.("process #{inspect(pid)} (#{inspect(m)}) died or stopped answering :sys.get_state after the load")
    {_, new_state} ->
      with %{__struct__: s} <- old_state, true <- function_exported?(s, :__struct__, 0) do
        want = s.__struct__() |> Map.from_struct() |> Map.keys() |> Enum.sort()
        got = (if is_map(new_state) and Map.has_key?(new_state, :__struct__), do: Map.from_struct(new_state), else: %{}) |> Map.keys() |> Enum.sort()
        if got != [] and got != want, do: fail.("#{inspect(m)} state keys #{inspect(got)} do not match the new #{inspect(s)} keys #{inspect(want)}")
      else
        _ -> :ok
      end
  end
end

for t <- topics do
  case Polianka.Topic.append(t, [%{"type" => "report.updated", "payload" => %{}}]) do
    {:ok, _} -> :ok
    other -> fail.("topic #{t} did not take an append after the load: #{inspect(other)}")
  end
end

IO.puts("hot_upgrade_check OK: #{length(before)} processes survived the load of #{length(mods)} modules")
System.halt(0)
