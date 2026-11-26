defmodule Mix.Tasks.Lint.Comments do
  @shortdoc "Advisory: lists added comment lines that narrate provenance"
  @moduledoc """
  `mix lint.comments --since <ref>`: prints comment lines added since `<ref>` that name a TypeScript port
  commit, a tracker id, a date or an attribution. Advisory only, always exits 0.
  """
  use Mix.Task

  @patterns [
    ~r/TS [0-9a-f]{7}/,
    ~r/\b[CRGBHJ]\d{1,3}\b/,
    ~r/access-v2-fix/,
    ~r/\(Lili,? ?\d/,
    ~r/\b20\d\d-\d\d-\d\d\b/,
    ~r/\b(r|s|L)_0[0-9a-z]{6,}/
  ]

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [since: :string])
    since = Keyword.get(opts, :since, "main")

    hits =
      for {path, text} <- Polianka.Lint.Git.added_lines(since, "*.ex") ++ Polianka.Lint.Git.added_lines(since, "*.exs"),
          hit?(text),
          do: "#{path}: #{String.trim(text)}"

    for h <- hits, do: Mix.shell().info(h)
    Mix.shell().info("lint.comments: #{length(hits)} added comment line(s) narrate provenance (advisory)")
  end

  @doc "True when `line` is a comment line (or has a trailing comment) that matches a provenance pattern."
  def hit?(line) do
    case Regex.run(~r/(?:^|\s)#(?!\{)(.*)$/, line) do
      [_, comment] -> Enum.any?(@patterns, &Regex.match?(&1, comment))
      _ -> false
    end
  end
end
