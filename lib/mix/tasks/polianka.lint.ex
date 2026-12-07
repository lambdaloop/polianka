defmodule Mix.Tasks.Polianka.Lint do
  @shortdoc "Project lint: to_string/interpolation on ledger values, bare `rescue _`"
  @moduledoc """
  Four checks over `lib/**/*.ex` that Credo does not ship (Credo is not a dependency):

    * `ledger_to_string`: `to_string/1`, `inspect`-less interpolation (`"\#{x}"`) or `String.Chars` on an
      expression that names a ledger value (`done_when`, `takeaway`, `notdone`, and the `why` field or key:
      `e.why`, `e["why"]`). Ledger values arrive as strings, maps or lists, so they must go through
      `Polianka.Boundary.Ledger` first. A bare `why` variable is the error reason of `{:error, why}` and
      `kind, why ->` across the code, not a ledger value, and anything under `inspect`/`Exception.*` is safe.
    * `bare_rescue`: a rescue clause that matches only the underscore (swallows every crash; use `Polianka.Safe.run/3`).

    * `config_env`: `Application.get_env(:polianka, ...)` (or fetch/put/delete) anywhere but `lib/polianka/config.ex`.

    * `state_write`: a file write outside `lib/polianka/persist*`: `File.write`/`rename`/`cp`/`touch`/`ln_s`, `File.open`
      for writing, `:file.write_file`, `Fs.write`, `Fsync.write_atomic` and the removed `Persist.write_plain`-style
      helpers are all findings. Edge state is a `Polianka.Persist` kind; any other file is written through
      `Polianka.Persist.Raw` with a literal class, and `lint/raw_write_allow.exs` lists the classes each file may
      write (a new raw write in an unlisted file fails).

  Findings are compared with `scripts/lint_baseline.txt` (`rule path count`, one per line): the task fails only on
  findings that are not in the baseline. `mix polianka.lint --update` rewrites the baseline.
  """
  use Mix.Task

  @baseline "scripts/lint_baseline.txt"
  @ledger_names ~w(why done_when takeaway notdone)a
  @ledger_strings Enum.map(@ledger_names, &Atom.to_string/1)
  # `why` names a ledger value only as a field or key, a bare `why` is an error reason
  @ledger_vars @ledger_names -- [:why]

  @impl Mix.Task
  def run(args) do
    findings = scan("lib")
    counts = counts(findings)

    if "--update" in args do
      File.mkdir_p!(Path.dirname(@baseline))
      lines = counts |> Enum.sort() |> Enum.map(fn {{rule, path}, n} -> "#{rule} #{path} #{n}" end)
      File.write!(@baseline, Enum.join(lines, "\n") <> "\n")
      Mix.shell().info("lint baseline written: #{length(findings)} finding(s) in #{map_size(counts)} file/rule pair(s)")
    else
      baseline = read_baseline()
      over = for {k, n} <- counts, n > Map.get(baseline, k, 0), do: {k, n - Map.get(baseline, k, 0)}

      case over do
        [] ->
          Mix.shell().info("lint ok (#{length(findings)} baselined finding(s))")

        _ ->
          bad = MapSet.new(over, &elem(&1, 0))

          for {rule, path, line, msg} <- findings,
              {rule, path} in bad,
              do: Mix.shell().error("#{path}:#{line}: #{rule}: #{msg}")

          Mix.raise("lint: #{Enum.sum(Enum.map(over, &elem(&1, 1)))} new finding(s) beyond #{@baseline}")
      end
    end
  end

  @doc "Findings per `{rule, path}`: the baseline stores these counts, so edits that only move lines stay green."
  def counts(findings), do: Enum.frequencies_by(findings, fn {rule, path, _, _} -> {rule, path} end)

  @doc "The baseline as `%{{rule, path} => count}`."
  def read_baseline do
    case File.read(@baseline) do
      {:ok, s} ->
        for line <- String.split(s, "\n", trim: true), [rule, path, n] <- [String.split(line, " ")], into: %{} do
          {{String.to_atom(rule), path}, String.to_integer(n)}
        end

      _ ->
        %{}
    end
  end

  @doc "Scans every .ex file under `dir`; returns `[{rule, path, line, message}]`."
  def scan(dir) do
    Path.wildcard(Path.join(dir, "**/*.ex"))
    |> Enum.sort()
    |> Polianka.Lint.Files.read!()
    |> Enum.flat_map(fn {path, src} -> scan_source(src, path) end)
  end

  @doc "Findings for one file."
  def scan_file(path), do: path |> File.read!() |> scan_source(path)

  @doc "Findings for a source string (the fixture tests use this)."
  def scan_source(src, path \\ "nofile") do
    case Code.string_to_quoted(src, columns: false, token_metadata: false) do
      {:ok, ast} ->
        {_, acc} = Macro.prewalk(ast, [], fn node, acc -> {node, check(node, path) ++ acc} end)
        Enum.reverse(acc)

      _ ->
        []
    end
  end

  # to_string(expr) / Kernel.to_string(expr)
  defp check({:to_string, meta, [arg]}, path), do: ledger_hit(arg, meta, path, "to_string on")

  defp check({{:., _, [{:__aliases__, _, [:Kernel]}, :to_string]}, meta, [arg]}, path),
    do: ledger_hit(arg, meta, path, "to_string on")

  # "#{expr}": the parser yields <<>> with {:"::", _, [{{:., _, [Kernel, :to_string]}, _, [expr]}, {:binary, _, _}]}
  defp check({:<<>>, _, parts}, path) when is_list(parts) do
    Enum.flat_map(parts, fn
      {:"::", _, [{{:., _, [Kernel, :to_string]}, meta, [arg]}, _]} -> ledger_hit(arg, meta, path, "interpolation of")
      _ -> []
    end)
  end

  # a rescue block with an underscore-only clause
  defp check({:rescue, clauses}, path) when is_list(clauses), do: rescue_hit(clauses, path)
  defp check({{:__block__, _, [:rescue]}, clauses}, path) when is_list(clauses), do: rescue_hit(clauses, path)
  # Application.get_env(:polianka, ...) and friends: only Polianka.Config reads the app env
  @env_fns ~w(get_env fetch_env fetch_env! put_env delete_env get_all_env)a
  defp check({{:., _, [{:__aliases__, _, [:Application]}, f]}, meta, [:polianka | _]}, path) when f in @env_fns,
    do: env_hit(f, meta, path)

  # write calls (`File.write`, `Fsync.write_atomic`, `Persist.Raw.*`, ...), see call_hit/6
  defp check({{:., _, [{:__aliases__, _, mods}, f]}, meta, args}, path) when is_list(args),
    do: call_hit(List.last(mods), mods, f, meta, args, path)

  defp check({{:., _, [mod, f]}, meta, args}, path) when mod in [:file, :prim_file] and is_list(args),
    do: erl_file_hit(mod, f, meta, args, path)

  # a new `def`/`defp g(map, key)` (or g/3 with a default) reader: boundary parsers produce structs, nothing else
  # reads raw maps. The two shared tolerant readers (web Data.g/2, Projection.Util.g/3) are the only exemptions.
  defp check({kind, meta, [{:when, _, [{:g, _, [_, _ | _] = a} | _]} | _]}, path)
       when kind in [:def, :defp] and length(a) <= 3,
       do: g_hit(meta, path)

  defp check({kind, meta, [{:g, _, [_, _ | _] = a} | _]}, path) when kind in [:def, :defp] and length(a) <= 3,
    do: g_hit(meta, path)

  defp check(_, _), do: []

  # Writes: edge state goes through a Polianka.Persist kind, every other file through Polianka.Persist.Raw with a class
  # that lint/raw_write_allow.exs lists for the file. The primitives and the old Persist helpers are findings.
  @file_writes ~w(write write! rename rename! cp cp! cp_r cp_r! touch touch! ln_s ln write_stream)a
  @prim_writes ~w(write write! rename write_atomic write_sync)a
  @old_helpers ~w(write_file write_file! write_plain write_plain! append append! rename rename!)a
  @raw_fns ~w(write write! write_atomic write_atomic! write_replace write_replace! write_sync append append! rename rename! copy copy! touch! symlink
              open_write open_write!)a

  # :file.write_file / :file.rename / :file.open for writing, :prim_file.*
  defp erl_file_hit(mod, f, meta, _, path) when f in [:write_file, :rename, :copy],
    do: write_hit(":#{mod}.#{f}", meta, path)

  defp erl_file_hit(_, :open, meta, args, path), do: open_hit(:open, meta, args, path)
  defp erl_file_hit(_, _, _, _, _), do: []

  defp call_hit(:File, [:File], f, meta, _, path) when f in @file_writes, do: write_hit("File.#{f}", meta, path)
  defp call_hit(:File, [:File], f, meta, args, path) when f in [:open, :open!], do: open_hit(f, meta, args, path)
  defp call_hit(:Fs, _, f, meta, _, path) when f in @prim_writes, do: write_hit("Fs.#{f}", meta, path)
  defp call_hit(:Fsync, _, f, meta, _, path) when f in @prim_writes, do: write_hit("Fsync.#{f}", meta, path)
  defp call_hit(:Persist, _, f, meta, _, path) when f in @old_helpers, do: write_hit("Persist.#{f}", meta, path)
  defp call_hit(:Raw, mods, f, meta, args, path) when f in @raw_fns, do: raw_hit(mods, f, meta, args, path)
  defp call_hit(_, _, _, _, _, _), do: []

  defp env_hit(f, meta, path) do
    if String.ends_with?(path, "lib/polianka/config.ex"),
      do: [],
      else: [
        {:config_env, path, meta[:line] || 0,
         "Application.#{f}(:polianka, ...) outside Polianka.Config: declare the key in Polianka.Config.Schema and use Config.get/2"}
      ]
  end

  # lib/mix: tasks that generate repo files, not state. event_store/fsync.ex and fs.ex: the primitives Persist and Raw
  # write through. config.ex: the user's settings file, not state.
  @write_exempt_dirs ["lib/polianka/persist", "lib/mix/"]
  @write_exempt_files ["event_store/fsync.ex", "lib/polianka/fs.ex", "lib/polianka/config.ex"]

  defp write_exempt?(path),
    do:
      Enum.any?(@write_exempt_dirs, &String.contains?(path, &1)) or
        Enum.any?(@write_exempt_files, &String.ends_with?(path, &1))

  defp write_hit(what, meta, path) do
    if write_exempt?(path),
      do: [],
      else: [
        {:state_write, path, meta[:line] || 0,
         "#{what} outside lib/polianka/persist: edge state is a Polianka.Persist kind, other files go through " <>
           "Polianka.Persist.Raw with a class from lint/raw_write_allow.exs"}
      ]
  end

  # File.open/:file.open with a literal mode list that writes
  defp open_hit(f, meta, [_path, modes | _], path) when is_list(modes) do
    if Enum.any?(modes, &(&1 in [:write, :append, :exclusive])),
      do: write_hit("File.#{f} for writing", meta, path),
      else: []
  end

  defp open_hit(_, _, _, _), do: []

  # Persist.Raw.fun(class, ...): the class is a literal atom and the file lists it in lint/raw_write_allow.exs
  defp raw_hit(mods, f, meta, args, path) do
    allowed = Map.get(raw_allow(), path, [])

    if write_exempt?(path) or mods not in [[:Raw], [:Polianka, :Persist, :Raw], [:Persist, :Raw]],
      do: [],
      else: raw_class_hit(args, allowed, f, meta, path)
  end

  defp raw_class_hit([class | _], allowed, f, meta, path) when is_atom(class) and class not in [nil, true, false],
    do: if(class in allowed, do: [], else: [raw_miss(f, class, meta, path)])

  defp raw_class_hit(_, _, f, meta, path),
    do: [{:state_write, path, meta[:line] || 0, "Persist.Raw.#{f}: the class must be a literal atom"}]

  defp raw_miss(f, class, meta, path),
    do:
      {:state_write, path, meta[:line] || 0,
       "Persist.Raw.#{f}(#{inspect(class)}, ...): #{path} is not allowed to write #{inspect(class)} files, add it to " <>
         "lint/raw_write_allow.exs only if the file is not edge state"}

  @allow_file "lint/raw_write_allow.exs"

  @doc "The raw-write allowlist `%{path => [class]}`; tests override it with `Process.put(:raw_write_allow, map)`."
  def raw_allow do
    case Process.get(:raw_write_allow) do
      nil ->
        map = if File.exists?(@allow_file), do: @allow_file |> Code.eval_file() |> elem(0), else: %{}
        Process.put(:raw_write_allow, map)
        map

      map ->
        map
    end
  end

  @shared_g ["lib/polianka_web/components/data.ex", "lib/polianka/projection/util.ex"]

  defp g_hit(meta, path) do
    if Enum.any?(@shared_g, &String.ends_with?(path, &1)),
      do: [],
      else: [
        {:local_g, path, meta[:line] || 0,
         "new `g/2` or `g/3` map reader, parse at the boundary into a struct (shared readers: Components.Data.g/2, Projection.Util.g/3)"}
      ]
  end

  defp rescue_hit(clauses, path) do
    for {:->, meta, [[{:_, _, ctx}], _]} when is_atom(ctx) <- clauses,
        do: {:bare_rescue, path, meta[:line] || 0, "bare `rescue _` swallows every crash, use Polianka.Safe.run/3"}
  end

  defp ledger_hit(arg, meta, path, what) do
    case ledger_name(arg) do
      nil ->
        []

      name ->
        [
          {:ledger_to_string, path, meta[:line] || 0,
           "#{what} the ledger value `#{name}`, parse it with Polianka.Boundary.Ledger first"}
        ]
    end
  end

  # a variable, struct/map field or Access key that names a ledger value
  defp ledger_name(arg) do
    {_, found} =
      Macro.prewalk(arg, nil, fn
        # inspect and Exception.format/message render any term, so nothing under them can crash
        {:inspect, _, args}, acc when is_list(args) ->
          {:ok, acc}

        {{:., _, [{:__aliases__, _, [:Exception]}, _]}, _, _}, acc ->
          {:ok, acc}

        {{:., _, [{:__aliases__, _, [:Kernel]}, :inspect]}, _, _}, acc ->
          {:ok, acc}

        {name, _, ctx} = n, nil when is_atom(name) and is_atom(ctx) and name in @ledger_vars ->
          {n, Atom.to_string(name)}

        {{:., _, [_, name]}, _, []} = n, nil when name in @ledger_names ->
          {n, Atom.to_string(name)}

        key, nil when is_binary(key) and key in @ledger_strings ->
          {key, key}

        n, acc ->
          {n, acc}
      end)

    found
  end
end
