exclude = [:e2e, :slow, :bench, :pending_fix]

exclude =
  case Polianka.TestSandbox.bwrap_unusable() do
    nil ->
      exclude

    why ->
      IO.puts("NOTE: nested bwrap is unusable here (#{why}); excluding @tag :bwrap tests")
      [{:bwrap, true} | exclude]
  end

# node runs the TS-table generator (tools/gen_defs.mjs); a machine without it skips those tests, like bwrap
exclude =
  if System.find_executable("node") do
    exclude
  else
    IO.puts("NOTE: node is not on PATH; excluding @tag :node tests")
    [{:node, true} | exclude]
  end

# assert_receive's default 100 ms flakes under a full-suite load; it only costs time on failure
ExUnit.start(exclude: exclude, assert_receive_timeout: 2_000)

Application.put_env(:polianka, :actions_call_timeout, 15_000)

# Never run against live data: the data dir must be a fresh temp dir and the endpoint off.
dd = Application.get_env(:polianka, :data_dir, "")
unless String.starts_with?(dd, System.tmp_dir!()) and
         Application.get_env(:polianka, PoliankaWeb.Endpoint, [])[:server] != true do
  raise "refusing to run tests: data_dir #{inspect(dd)} / endpoint server must be temp and off"
end
