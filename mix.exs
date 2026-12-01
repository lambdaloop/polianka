defmodule Polianka.MixProject do
  use Mix.Project

  def project do
    [
      app: :polianka,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      # standalone scripts under test/ (run by hand), not test files
      test_ignore_filters: [
        &String.ends_with?(&1, "/boot_trace.exs"),
        &String.contains?(&1, "/support/"),
        &String.ends_with?(&1, "/boot/cold_start.exs")
      ],
      aliases: [
        test: &test_alias/1,
        lint: &lint_alias/1,
        safety: &safety_alias/1,
        "test.upgrade": &upgrade_alias/1,
        "upgrade.capture": &capture_alias/1,
        "parity.full": &parity_full_alias/1,
        "replay.check": &replay_alias/1,
        "read.bench": &read_bench_alias/1
      ],
      releases: [
        polianka: [include_executables_for: [:unix], strip_beams: false]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :inets, :ssl], mod: {Polianka.Application, []}]
  end

  def cli do
    [preferred_envs: [test: :test, lint: :test, "replay.check": :test, "read.bench": :test]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # `mix test` with no path runs the whole suite as N parallel BEAMs (scripts/test_partitioned.sh).
  # Any argument that names an existing file or directory, --slowest or --repeat-until-failure runs one BEAM.
  # POLIANKA_TEST_BEAMS=1 turns the split off.
  defp test_alias(args) do
    beams = "POLIANKA_TEST_BEAMS" |> System.get_env("8") |> String.to_integer()

    # a path may carry a line suffix (test/x_test.exs:83), so check the part before the colon
    file_arg? = fn arg -> arg |> String.split(":", parts: 2) |> hd() |> File.exists?() end

    single? =
      beams <= 1 or Enum.any?(args, file_arg?) or
        Enum.any?(args, &String.starts_with?(&1, ["--slowest", "--repeat-until-failure"]))

    if single? do
      Mix.Task.run("test", args)
    else
      runner = Path.expand("scripts/test_partitioned.sh", __DIR__)

      case System.cmd(runner, [Integer.to_string(beams) | args], into: IO.stream(), stderr_to_stdout: true) do
        {_, 0} -> :ok
        {_, status} -> Mix.raise("partitioned test run failed with exit #{status}")
      end
    end
  end

  # `mix lint`: the land check (format check of the changed files first, then credo diff and the size, boundary,
  # comment and robust gates).
  # credo diff compares with the merge base of main, so it only reports issues in changed code.
  # POLIANKA_LINT_BASE names another base ref (a branch whose first commit is a pure module move, where every
  # moved finding would otherwise read as new because credo matches issues by module-qualified scope).
  defp lint_alias(_args) do
    base = System.get_env("POLIANKA_LINT_BASE", "main")
    # until .credo.exs is on main, the base run would use Credo defaults and report thousands of "new" issues
    credo? = match?({_, 0}, System.cmd("git", ["cat-file", "-e", base <> ":.credo.exs"], stderr_to_stdout: true))
    if not credo?, do: Mix.shell().info("lint: skipping credo diff, main has no .credo.exs yet")

    for {task, args} <- [
          # changed files only, the whole tree when the formatter setup changed (lib/mix/tasks/lint.format.ex)
          {"lint.format", ["--since", base]},
          # credo diff against the merge base, the base tree exported instead of cloned (lib/mix/tasks/lint.credo.ex);
          # DuplicatedCode is global and reports old pairs as new in diff mode, so it stays out of the gate
          {"lint.credo", ["--base", base, "--strict", "--ignore-checks", "DuplicatedCode"]},
          {"lint.size", ["--since", base]},
          {"lint.boundary", []},
          {"lint.comments", ["--since", base]},
          {"lint.robust", []},
          {"lint.conflicts", []},
          {"config.docs", ["--check"]},
          {"polianka.lint", []}
        ],
        task != "lint.credo" or credo? do
      Mix.Task.run(task, args)
    end
  end

  # the step-00 safety nets: advertised tools, route smoke, replay parity, delivery contracts,
  # the 30 formerly untested behaviours and the live-pid upgrade tests, in one BEAM
  defp safety_alias(args) do
    Mix.Task.run("polianka.state_shapes", ["--check"])

    Mix.Task.run(
      "test",
      ~w(test/tools/advertised_snapshot_test.exs test/web/route_smoke_test.exs test/parity test/contract test/safety test/release test/upgrade test/latency --include upgrade --include latency) ++
        args
    )
  end

  # spec 04/00: every stored event and ledger entry of a scrubbed core.db copy goes through today's boundary
  # parsers, 0 failures. `mix replay.check [--dir DIR]` (default dev/data/replay, or POLIANKA_REPLAY_DIR).
  defp replay_alias(args) do
    {opts, rest, _} = OptionParser.parse(args, strict: [dir: :string])
    if opts[:dir], do: System.put_env("POLIANKA_REPLAY_DIR", opts[:dir])
    Mix.Task.run("test", ["test/replay/replay_test.exs", "--include", "replay"] ++ rest)
  end

  # Read-model measurement on a COPY of core.db: folds the biggest topics into the tables, checks parity of every
  # table (TablesParity.report) and prints node read p99 plus page-key times to DIR/page_cache_replay.json.
  # `mix read.bench --db COPY_DIR [--out DIR]`; refuses the live data dir (POLIANKA_DATA or var/data).
  defp read_bench_alias(args) do
    {opts, rest, _} = OptionParser.parse(args, strict: [db: :string, out: :string])
    db = Path.expand(opts[:db] || Mix.raise("read.bench needs --db DIR (a copy of the data dir holding core.db)"))
    live = [System.get_env("POLIANKA_DATA"), "var/data"] |> Enum.filter(& &1) |> Enum.map(&Path.expand/1)
    if db in live, do: Mix.raise("read.bench refuses the live data dir #{db}; pass a copy")
    System.put_env("POLIANKA_REPLAY_DIR", db)
    System.put_env("PAGE_CACHE_OUT", Path.expand(opts[:out] || System.tmp_dir!()))
    Mix.Task.run("test", ["test/bench/page_cache_replay_test.exs", "--include", "replay"] ++ rest)
  end

  defp upgrade_alias(args), do: Mix.Task.run("test", ["test/upgrade", "--include", "upgrade"] ++ args)

  # writes test/upgrade/states/*.term from the running release (spec 00 step 7)
  defp capture_alias(args), do: Mix.Task.run("test", ["test/upgrade/capture_test.exs", "--include", "capture"] ++ args)

  # `--db COPY` folds every topic of a copy of core.db (PE_PARITY_DB); never pass the live file
  defp parity_full_alias(args) do
    {opts, rest, _} = OptionParser.parse(args, strict: [db: :string])
    if db = opts[:db], do: System.put_env("PE_PARITY_DB", Path.expand(db))
    files = if opts[:db], do: ["test/parity/fixture_parity_test.exs"], else: ["test/parity"]
    Mix.Task.run("test", files ++ ["--include", "replay"] ++ rest)
  end

  defp deps do
    [
      {:exqlite, "~> 0.27"},
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.1"},
      {:phoenix_html, "~> 4.2"},
      {:bandit, "~> 1.6"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.1"},
      {:phoenix_live_dashboard, "~> 0.8"},
      {:lazy_html, ">= 0.1.0", only: :test},
      {:stream_data, "~> 1.1", only: :test},
      {:mox, "~> 1.2", only: :test},
      {:sobelow, "~> 0.13", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:nimble_options, "~> 1.1"},
      {:muontrap, "~> 1.5"},
      {:argon2_elixir, "~> 4.1"},
      # the jcode supervisor protocol (jcode/protocol); dependencies point one way, polianka -> jcode
      {:jcode_protocol, path: "jcode/elixir/jcode_protocol"}
    ]
  end
end
