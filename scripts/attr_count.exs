# Item 22: count function components (def name(assigns) in modules that use Phoenix.Component
# or PoliankaWeb :html/:live_view) that have no `attr`/`slot` declaration right before them.
# Usage: elixir scripts/attr_count.exs [--update]   (count only: no code is changed)
# Prints "components N with_attr M without_attr K" and compares K with scripts/attr_count_baseline.txt:
# fails when K grows, so new components must declare attr.
defmodule AttrCount do
  def files(dir) do
    Path.wildcard(Path.join(dir, "**/*.ex"))
  end

  def uses_component?(ast) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {:use, _, [{:__aliases__, _, [:Phoenix, :Component]} | _]} = n, _ -> {n, true}
        {:use, _, [{:__aliases__, _, [:PoliankaWeb]}, kind | _]} = n, acc when kind in [:html, :live_component, :component] -> {n, acc or true}
        {:import, _, [{:__aliases__, _, [:Phoenix, :Component]} | _]} = n, _ -> {n, true}
        n, acc -> {n, acc}
      end)

    found
  end

  # statements of each module body in order
  def bodies(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_, [do: body]]} = n, acc -> {n, [body | acc]}
        n, acc -> {n, acc}
      end)

    Enum.map(acc, fn
      {:__block__, _, stmts} -> stmts
      stmt -> [stmt]
    end)
  end

  def scan(stmts) do
    {out, _} =
      Enum.reduce(stmts, {[], false}, fn
        {:attr, _, _}, {out, _} -> {out, true}
        {:slot, _, _}, {out, _} -> {out, true}
        {:def, _, [{name, _, [{:assigns, _, ctx}]} | _]}, {out, decl} when is_atom(ctx) -> {[{name, decl} | out], false}
        {:def, _, [{:when, _, [{name, _, [{:assigns, _, ctx}]} | _]} | _]}, {out, decl} when is_atom(ctx) -> {[{name, decl} | out], false}
        {kind, _, _}, {out, decl} when kind in [:def, :defp, :defmacro] -> {out, if(kind == :def, do: false, else: decl)}
        _, acc -> acc
      end)

    Enum.reverse(out)
  end
end

root = Path.expand("..", __DIR__)

comps =
  for f <- AttrCount.files(Path.join(root, "lib")),
      {:ok, ast} = Code.string_to_quoted(File.read!(f)),
      AttrCount.uses_component?(ast),
      stmts <- AttrCount.bodies(ast),
      {name, decl} <- AttrCount.scan(stmts),
      do: {Path.relative_to(f, root), name, decl}

total = length(comps)
with = Enum.count(comps, &elem(&1, 2))
without = total - with
line = "components #{total} with_attr #{with} without_attr #{without}"
IO.puts(line)

base = Path.join(root, "scripts/attr_count_baseline.txt")

cond do
  "--update" in System.argv() ->
    File.write!(base, line <> "\n")
    IO.puts("baseline written")

  true ->
    [_, _, _, _, _, b] = base |> File.read!() |> String.trim() |> String.split(" ")
    b = String.to_integer(b)

    if without > b do
      IO.puts("attr check FAIL: #{without} components without attr, baseline #{b}. New function components must declare attr/slot.")
      for {f, n, false} <- comps, do: IO.puts("  #{f}: #{n}/1")
      System.halt(1)
    else
      IO.puts("attr check ok (without_attr #{without} <= baseline #{b})")
    end
end
