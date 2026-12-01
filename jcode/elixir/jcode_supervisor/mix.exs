defmodule JcodeSupervisor.MixProject do
  use Mix.Project

  def project do
    [
      app: :jcode_supervisor,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: if(Mix.env() == :test, do: ["lib", "test/support"], else: ["lib"]),
      deps: [{:jcode_protocol, path: "../jcode_protocol"}],
      releases: releases()
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto], mod: {JcodeSupervisor.Application, []}]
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
