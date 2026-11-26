defmodule Mix.Tasks.Polianka.Lint do
  @shortdoc "Project lint: to_string/interpolation on ledger values, bare `rescue _`"
  @moduledoc """
  Four checks over `lib/**/*.ex` that Credo does not ship (Credo is not a dependency):

    * `ledger_to_string`: `to_string/1`, `inspect`-less interpolation (`"\#{x}"`) or `String.Chars` on an
      expression that names a ledger value (`why`, `done_when`, `takeaway`, `notdone`). Ledger values arrive
      as strings, maps or lists, so they must go through `Polianka.Boundary.Ledger` first.
    * `bare_rescue`: a rescue clause that matches only the underscore (swallows every crash; use `Polianka.Safe.run/3`).

    * `config_env`: `Application.get_env(:polianka, ...)` (or fetch/put/delete) anywhere but `lib/polianka/config.ex`.

    * `state_write`: `File.write`/`File.write!`/`File.rename` outside `lib/polianka/persist*` (ratchet: today's sites are
      baselined, a new one fails, step 15 moves them onto `Polianka.Persist` and shrinks the baseline).

  Findings are compared with `scripts/lint_baseline.txt` (`rule path count`, one per line): the task fails only on
  findings that are not in the baseline. `mix polianka.lint --update` rewrites the baseline.
  """
  use Mix.Task

  @baseline "scripts/lint_baseline.txt"
  @ledger_names ~w(why done_when takeaway notdone)a
  @ledger_strings Enum.map(@ledger_names, &Atom.to_string/1)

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
  def scan(dir), do: Path.wildcard(Path.join(dir, "**/*.ex")) |> Enum.sort() |> Enum.flat_map(&scan_file/1)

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

  # File.write under var/ outside lib/polianka/persist*: edge state goes through Polianka.Persist
  @write_fns ~w(write write! rename)a
  defp check({{:., _, [{:__aliases__, _, [:File]}, f]}, meta, _}, path) when f in @write_fns,
    do: write_hit(f, meta, path)

  # a new `def`/`defp g(map, key)` (or g/3 with a default) reader: boundary parsers produce structs, nothing else
  # reads raw maps. The two shared tolerant readers (web Data.g/2, Projection.Util.g/3) are the only exemptions.
  defp check({kind, meta, [{:when, _, [{:g, _, [_, _ | _] = a} | _]} | _]}, path)
       when kind in [:def, :defp] and length(a) <= 3,
       do: g_hit(meta, path)

  defp check({kind, meta, [{:g, _, [_, _ | _] = a} | _]}, path) when kind in [:def, :defp] and length(a) <= 3,
    do: g_hit(meta, path)

  defp check(_, _), do: []

  defp env_hit(f, meta, path) do
    if String.ends_with?(path, "lib/polianka/config.ex"),
      do: [],
      else: [
        {:config_env, path, meta[:line] || 0,
         "Application.#{f}(:polianka, ...) outside Polianka.Config: declare the key in Polianka.Config.Schema and use Config.get/2"}
      ]
  end

  defp write_hit(f, meta, path) do
    # lib/mix: tasks that generate repo files, not state. event_store/fsync.ex: the primitive Persist
    # writes through. config.ex: the user's settings file, not state.
    exempt = ["lib/polianka/persist", "lib/mix/"]
    ends = ["event_store/fsync.ex", "lib/polianka/config.ex"]

    if Enum.any?(exempt, &String.contains?(path, &1)) or Enum.any?(ends, &String.ends_with?(path, &1)),
      do: [],
      else: [
        {:state_write, path, meta[:line] || 0,
         "File.#{f} outside lib/polianka/persist: edge state under var/ goes through Polianka.Persist"}
      ]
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
        {name, _, ctx} = n, nil when is_atom(name) and is_atom(ctx) and name in @ledger_names ->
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
