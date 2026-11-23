exclude = [:e2e, :slow, :bench, :pending_fix]

exclude =
  case Polianka.TestSandbox.bwrap_unusable() do
    nil ->
      exclude

    why ->
      IO.puts("NOTE: nested bwrap is unusable here (#{why}); excluding @tag :bwrap tests")
      [{:bwrap, true} | exclude]
  end

# assert_receive's default 100 ms flakes under a full-suite load; it only costs time on failure
ExUnit.start(exclude: exclude, assert_receive_timeout: 2_000)

Application.put_env(:polianka, :actions_call_timeout, 15_000)
