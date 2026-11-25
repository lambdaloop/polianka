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
      test_ignore_filters: [&String.ends_with?(&1, "/boot_trace.exs"), &String.contains?(&1, "/support/"), &String.ends_with?(&1, "/boot/cold_start.exs")],
      releases: [
        polianka: [include_executables_for: [:unix], strip_beams: false]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto, :inets, :ssl], mod: {Polianka.Application, []}]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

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
      {:nimble_options, "~> 1.1"},
      {:muontrap, "~> 1.5"},
      {:argon2_elixir, "~> 4.1"}
    ]
  end
end
