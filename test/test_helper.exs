exclude = [:e2e, :slow, :bench, :pending_fix]

exclude =
  case Polianka.TestSandbox.bwrap_unusable() do
    nil ->
      exclude

    why ->
      IO.puts("NOTE: nested bwrap is unusable here (#{why}); excluding @tag :bwrap tests")
      [{:bwrap, true} | exclude]
  end

ExUnit.start(exclude: exclude)
