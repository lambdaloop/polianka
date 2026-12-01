# Proposed Credo config for polianka-elixir (staged: new code strict, old code baselined via `mix credo diff`).
%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/", "test/", "config/"],
        # generated protocol code is not hand-written
        excluded: [~r"/_build/", ~r"/deps/", "lib/polianka/protocol/generated.ex"]
      },
      strict: true,
      # credo skips a file whose parse takes longer than this (default 5 s), which under a loaded machine silently
      # drops dozens of files from the analysis
      parse_timeout: 120_000,
      color: true,
      checks: %{
        # `extra` adds to / overrides Credo defaults (an `enabled` list would REPLACE them)
        extra: [
          # --- Readability: keep, except ModuleDoc (off: internal app, and @moduledoc
          # boilerplate would add noise; module-level "why" belongs in the first comment block)
                    {Credo.Check.Readability.MaxLineLength, [max_length: 120, ignore_strings: true, ignore_heredocs: true]},
          {Credo.Check.Readability.AliasOrder, []},
          {Credo.Check.Readability.PredicateFunctionNames, []},
          {Credo.Check.Readability.WithSingleClause, []},
                    # --- Refactor (size / shape)
          {Credo.Check.Refactor.CyclomaticComplexity, [max_complexity: 12]},
          {Credo.Check.Refactor.Nesting, [max_nesting: 3]},
          {Credo.Check.Refactor.FunctionArity, [max_arity: 6]},
          {Credo.Check.Refactor.ABCSize, [max_size: 50]},
          {Credo.Check.Refactor.LongQuoteBlocks, [max_line_count: 150]},
          {Credo.Check.Refactor.CondStatements, []},
          {Credo.Check.Refactor.WithClauses, []},
          {Credo.Check.Refactor.Apply, []},
          # --- Design
          {Credo.Check.Design.DuplicatedCode, [mass_threshold: 60]},
          {Credo.Check.Design.TagTODO, [exit_status: 0]},
          {Credo.Check.Design.AliasUsage, [if_nested_deeper_than: 2, if_called_more_often_than: 1]},
          # --- Warning: all defaults stay on; add opt-in ones
          {Credo.Check.Warning.UnsafeToAtom, []},
          {Credo.Check.Warning.MixEnv, []},
          {Credo.Check.Warning.LeakyEnvironment, []},
          {Credo.Check.Warning.MapGetUnsafePass, []},
          {Credo.Check.Warning.UnusedEnumOperation, []},
          {Credo.Check.Warning.SpecWithStruct, []}
        ],
        disabled: [
          # off: internal app; module-level "why" lives in the first comment block
          {Credo.Check.Readability.ModuleDoc, []},
          # off: one-line `x; y` is used for short test setup and pipelines; formatter owns layout
          {Credo.Check.Readability.Semicolons, []}
        ]
        # Function length (40) and module length (800) are enforced by
        # scripts/size_gate.exs (see lint.md); Credo has no built-in check for them.
      }
    }
  ]
}
