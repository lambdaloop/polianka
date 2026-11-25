defmodule Mix.Tasks.Parity.Scrub do
  @shortdoc "Fail if a parity golden holds wall-clock times, real ULIDs, or paths"
  @moduledoc "Checks `test/parity/golden/*.json` contain only scrubbed, synthetic data."
  use Mix.Task

  @bad [
    {~r/\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z/, "millisecond timestamp (wall clock)"},
    {~r/\b[a-z]+_[0-9A-HJKMNP-TV-Z]{26}\b/, "unscrubbed ULID"},
    {~r{/(home|groups|Users)/}, "absolute path"}
  ]

  @impl true
  def run(_) do
    files = Path.wildcard("test/parity/golden/*.json")
    if files == [], do: Mix.raise("no goldens found, run `mix parity.capture`")

    bad =
      for f <- files, {re, what} <- @bad, Regex.match?(re, File.read!(f)), do: "#{Path.basename(f)}: #{what}"

    if bad != [], do: Mix.raise("goldens not scrubbed:\n  " <> Enum.join(bad, "\n  "))
    Mix.shell().info("#{length(files)} goldens clean")
  end
end
