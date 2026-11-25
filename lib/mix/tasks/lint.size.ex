defmodule Mix.Tasks.Lint.Size do
  @shortdoc "Fails on new or grown functions over 40 lines and modules over 800 lines"
  @moduledoc """
  `mix lint.size --since <ref>`: looks at the `lib/**/*.ex` files changed since `<ref>` (merge base with HEAD,
  working tree included) and fails when a function is new or grew and is over 40 lines, or a module is new
  or grew and is over 800 lines. A function is the span from its first clause to the end of its last clause.
  Untouched old code never fails. `lib/polianka/protocol/generated.ex` is skipped.
  Prints `file:line name lines` per finding.
  """
  use Mix.Task

  @max_fun 40
  @max_mod 800
  @skip ["lib/polianka/protocol/generated.ex"]

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [since: :string])
    since = Keyword.get(opts, :since, "main")

    findings =
      for path <- Polianka.Lint.Git.changed_files(since, "lib/**/*.ex"), path not in @skip, f <- check(Polianka.Lint.Git.show(since, path), File.read!(path), path), do: f

    for {path, line, name, n} <- findings, do: Mix.shell().error("#{path}:#{line} #{name} #{n}")

    case findings do
      [] -> Mix.shell().info("lint.size ok")
      _ -> Mix.raise("lint.size: #{length(findings)} function(s) or module(s) over the limit that are new or grew (functions #{@max_fun}, modules #{@max_mod})")
    end
  end

  @doc """
  Findings `[{path, line, name, lines}]` for one file. `old` is the source at the base ref (`nil` when the
  file is new). Only entries that are new or longer than before and over the limit are returned.
  """
  def check(old, new, path) do
    old_m = if old, do: measure(old), else: %{funs: %{}, mods: %{}}
    new_m = measure(new)

    funs = for {k, {line, n}} <- new_m.funs, n > @max_fun, grew?(old_m.funs[k], n), do: {path, line, fun_name(k), n}
    mods = for {k, {line, n}} <- new_m.mods, n > @max_mod, grew?(old_m.mods[k], n), do: {path, line, inspect(k), n}
    Enum.sort(funs ++ mods)
  end

  defp grew?(nil, _), do: true
  defp grew?({_, old_n}, n), do: n > old_n

  defp fun_name({mod, name, arity}), do: "#{inspect(mod)}.#{name}/#{arity}"

  @doc "`%{funs: %{{module, name, arity} => {line, lines}}, mods: %{module => {line, lines}}}` for a source string."
  def measure(src) do
    case Code.string_to_quoted(src, columns: true, token_metadata: true) do
      {:ok, ast} ->
        acc = walk(ast, nil, %{funs: %{}, mods: %{}})
        %{acc | funs: Map.new(acc.funs, fn {k, {first, last}} -> {k, {first, last - first + 1}} end)}

      _ ->
        %{funs: %{}, mods: %{}}
    end
  end

  defp walk({:defmodule, meta, [{:__aliases__, _, parts}, [{_, body}]]} = node, parent, acc) do
    mod = if parent, do: Module.concat(parent, Module.concat(parts)), else: Module.concat(parts)
    line = meta[:line]
    acc = put_in(acc.mods[mod], {line, last_line(meta, node) - line + 1})
    walk(body, mod, acc)
  end

  defp walk({kind, meta, [head | _]} = node, mod, acc) when kind in [:def, :defp] and not is_nil(mod) do
    case head_name(head) do
      {name, arity} ->
        first = meta[:line]
        last = last_line(meta, node)
        # clauses of one function merge: first clause line to the end of the last clause
        update_in(acc.funs, &Map.update(&1, {mod, name, arity}, {first, last}, fn {f0, _} -> {f0, last} end))

      nil ->
        acc
    end
  end

  defp walk({_, _, args}, mod, acc) when is_list(args), do: Enum.reduce(args, acc, &walk(&1, mod, &2))
  defp walk({a, b}, mod, acc), do: walk(b, mod, walk(a, mod, acc))
  defp walk(list, mod, acc) when is_list(list), do: Enum.reduce(list, acc, &walk(&1, mod, &2))
  defp walk(_, _, acc), do: acc

  defp head_name({:when, _, [head | _]}), do: head_name(head)
  defp head_name({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp head_name({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {name, 0}
  defp head_name(_), do: nil

  # the last line the node touches (the `end` of a do-block, or its last token otherwise)
  defp last_line(meta, node) do
    {_, max} =
      Macro.prewalk(node, meta[:line] || 0, fn
        {_, m, _} = n, acc when is_list(m) -> {n, Enum.max([acc, m[:line] || 0, m[:end][:line] || 0, m[:closing][:line] || 0])}
        n, acc -> {n, acc}
      end)

    max
  end
end
