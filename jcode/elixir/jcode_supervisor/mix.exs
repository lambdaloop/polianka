defmodule JcodeSupervisor.MixProject do
  use Mix.Project

  def project do
    [
      app: :jcode_supervisor,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: [{:jcode_protocol, path: "../jcode_protocol"}, {:exqlite, "~> 0.43"}],
      releases: releases()
    ]
  end

  # The pure records core (record, rules, sql, kinds) is shared with polianka: compiled from its source, not copied.
  @records_core ~w(record rules sql kinds)
                |> Enum.map(&Path.expand("../../../lib/polianka/records/#{&1}.ex", __DIR__))

  defp elixirc_paths(:test), do: ["lib", "test/support" | @records_core]
  defp elixirc_paths(_), do: ["lib" | @records_core]

  def application do
    [extra_applications: [:logger], mod: {JcodeSupervisor.Application, []}]
  end

  # `bin/jcode-supervisor <rust-binary> [rust args...]` (rel/overlays/bin/jcode-supervisor) runs the release's
  # `eval` with the arguments passed through. Bundled ERTS: the release needs no Erlang or Elixir on PATH.
  defp releases do
    [
      jcode_supervisor: [
        include_erts: true,
        include_executables_for: [:unix],
        strip_beams: true
      ]
    ]
  end
end
