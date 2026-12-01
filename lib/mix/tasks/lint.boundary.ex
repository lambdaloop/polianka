defmodule Mix.Tasks.Lint.Boundary do
  @shortdoc "Fails on a new call from a core module into an edge module"
  @moduledoc """
  `mix lint.boundary`: the core/edge boundary is events up, commands down; core never reads edge memory.
  Builds the file dependency graph with `mix xref graph --format dot`, maps files to the modules they define
  and fails on a core file that depends on an edge file unless the pair is listed in `lint/boundary_allow.exs`
  (a list of `%{from: file, to: file, reason: text}`).

  Core = `Polianka.Core*`, `Polianka.EventStore*`, `Polianka.Topic*`, `Polianka.Projection*`, `PoliankaWeb*`.
  Edge = `Polianka.Edge*`, `Polianka.Session*`, `Polianka.Jcode*`, `Polianka.Root*`, `Polianka.Watches*`,
  `Polianka.Broker*`, `Polianka.Worktrees*`.

  `--write-allow` rewrites the allow list from today's calls (reason kept for pairs already listed).
  Later steps delete entries as they remove the calls.
  """
  use Mix.Task

  @allow "lint/boundary_allow.exs"
  @core ~w(Polianka.Core Polianka.EventStore Polianka.Topic Polianka.Projection PoliankaWeb)
  @edge ~w(Polianka.Edge Polianka.Session Polianka.Jcode Polianka.Root Polianka.Watches Polianka.Broker Polianka.Worktrees)

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [write_allow: :boolean])
    pairs = violations(graph(), file_modules())

    if opts[:write_allow] do
      write_allow(pairs)
    else
      allowed = MapSet.new(read_allow(), &{&1.from, &1.to})
      bad = Enum.reject(pairs, &(&1 in allowed))
      for {from, to} <- bad, do: Mix.shell().error("#{from} -> #{to}: core calls into an edge module")

      case bad do
        [] -> Mix.shell().info("lint.boundary ok (#{length(pairs)} allowed core->edge file pair(s))")
        _ -> Mix.raise("lint.boundary: #{length(bad)} new core->edge dependency(ies), see lint/boundary_allow.exs")
      end
    end
  end

  @doc "Core-to-edge file pairs. `edges` is `[{from, to}]`, `modules` is `%{file => [module]}`."
  def violations(edges, modules) do
    edges
    |> Enum.filter(fn {from, to} -> core?(modules[from]) and edge?(modules[to]) end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Edges `[{from, to}]` parsed from `mix xref graph --format dot` output."
  def parse_dot(text) do
    for [from, to] <- Regex.scan(~r/^\s*"([^"]+)" -> "([^"]+)"/m, text, capture: :all_but_first), do: {from, to}
  end

  @doc "Module names (strings) defined in a source string, nested ones with their full name."
  def defined_modules(src) do
    case Code.string_to_quoted(src) do
      {:ok, ast} -> ast |> collect(nil, []) |> Enum.reverse()
      _ -> []
    end
  end

  defp collect({:defmodule, _, [{:__aliases__, _, parts}, [{_, body}]]}, parent, acc) do
    name = Enum.map_join(parts, ".", &to_string/1)
    full = if parent, do: parent <> "." <> name, else: name
    collect(body, full, [full | acc])
  end

  defp collect({_, _, args}, parent, acc) when is_list(args), do: Enum.reduce(args, acc, &collect(&1, parent, &2))
  defp collect({a, b}, parent, acc), do: collect(b, parent, collect(a, parent, acc))
  defp collect(list, parent, acc) when is_list(list), do: Enum.reduce(list, acc, &collect(&1, parent, &2))
  defp collect(_, _, acc), do: acc

  defp core?(mods), do: Enum.any?(mods || [], &under?(&1, @core))
  defp edge?(mods), do: Enum.any?(mods || [], &under?(&1, @edge))

  defp under?(mod, prefixes), do: Enum.any?(prefixes, &(mod == &1 or String.starts_with?(mod, &1)))

  defp graph do
    tmp = Path.join(System.tmp_dir!(), "boundary-#{System.unique_integer([:positive])}.dot")

    shell = Mix.shell()
    # in this VM: a separate `mix xref` starts a VM and rechecks the build, 10 to 15 s on a loaded node; the quiet
    # shell drops xref's "Generated ... dot" lines
    Mix.shell(Mix.Shell.Quiet)

    try do
      Mix.Task.rerun("xref", ["graph", "--format", "dot", "--output", tmp])
      Mix.shell(shell)
      tmp |> File.read!() |> parse_dot()
    after
      Mix.shell(shell)
      File.rm(tmp)
    end
  end

  defp file_modules do
    for {path, src} <- Polianka.Lint.Files.read!(Path.wildcard("lib/**/*.ex")),
        into: %{},
        do: {path, defined_modules(src)}
  end

  defp read_allow do
    case File.read(@allow) do
      {:ok, _} -> @allow |> Code.eval_file() |> elem(0)
      _ -> []
    end
  end

  defp write_allow(pairs) do
    reasons = Map.new(read_allow(), &{{&1.from, &1.to}, &1.reason})

    entries =
      for {from, to} = k <- pairs do
        reason = Map.get(reasons, k, "existing call when the boundary check was added")
        "  %{from: #{inspect(from)}, to: #{inspect(to)}, reason: #{inspect(reason)}}"
      end

    File.mkdir_p!(Path.dirname(@allow))

    File.write!(
      @allow,
      "# Allowed core -> edge file dependencies (mix lint.boundary). Each step that removes a call deletes its entry.\n[\n#{Enum.join(entries, ",\n")}\n]\n"
    )

    Mix.shell().info("lint.boundary: wrote #{length(pairs)} entries to #{@allow}")
  end
end
