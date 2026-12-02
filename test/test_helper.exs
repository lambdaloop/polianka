# :upgrade runs with `mix test.upgrade`
# :replay needs dev/data/replay (a scrubbed copy of live data, see test/replay/replay_test.exs); run with --only replay
# :real_copy proves step 22 on a copy of core.db (test/backup/real_copy_test.exs header says how)
# :known_gap asserts the target of the command log (spec 06, test/known_gaps.txt); run with --include known_gap
exclude = [:e2e, :slow, :bench, :pending_fix, :replay, :upgrade, :latency, :browser, :capture, :known_gap, :real_copy]

exclude =
  case Polianka.TestSandbox.bwrap_unusable() do
    nil ->
      exclude

    why ->
      IO.puts(
        "NOTE: @tag :bwrap tests are excluded: bwrap cannot nest in this environment (#{why}). This is a test-environment limit, not a sandbox bug."
      )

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

# `@tag :tmp_dir` puts each test's directory under <project>/tmp. When the checkout is on a network
# mount (NFS) every fsync there costs ~13 ms and stalls for seconds under load (the broker and
# session tests fsync on each write), which made 5 s GenServer calls time out. So `tmp` becomes a
# symlink to local disk, one directory per checkout. A real `tmp` directory is left alone.
tmp = Path.join(File.cwd!(), "tmp")

local =
  Path.join(System.tmp_dir!(), "polianka-exunit-" <> Base.url_encode64(:crypto.hash(:md5, File.cwd!()), padding: false))

case File.read_link(tmp) do
  {:ok, ^local} ->
    File.mkdir_p!(local)

  {:error, :enoent} ->
    File.mkdir_p!(local)
    _ = File.ln_s(local, tmp)

  _ ->
    :ok
end

# assert_receive's default 100 ms flakes under a full-suite load (a 2 s budget still did on a loaded host);
# it only costs time on failure
ExUnit.start(exclude: exclude, assert_receive_timeout: 10_000)

Application.put_env(:polianka, :actions_call_timeout, 15_000)

# `Polianka.Config.put_test/2` overrides are erased when the test ends: lib/ has no ExUnit reference, the hook is here
:persistent_term.put({Polianka.Config, :test_on_exit}, fn pk ->
  ExUnit.Callbacks.on_exit(fn -> :persistent_term.erase(pk) end)
end)

# The broker treats /tmp as regenerable (a delete there needs no card) and every test dir lives there, so by default no
# temp dir counts. A test opts a session in with `:persistent_term.put({:test_broker_ctx, session}, %{scratch: [..]})`.
Application.put_env(:polianka, :test_broker_ctx, fn session ->
  Map.put_new(:persistent_term.get({:test_broker_ctx, session}, %{}), :temp_dirs, [])
end)

# Never run against live data: the data dir must be a fresh temp dir and the endpoint off.
dd = Application.get_env(:polianka, :data_dir, "")

unless String.starts_with?(dd, System.tmp_dir!()) and
         Application.get_env(:polianka, PoliankaWeb.Endpoint, [])[:server] != true do
  raise "refusing to run tests: data_dir #{inspect(dd)} / endpoint server must be temp and off"
end

# Partitioned BEAMs share /tmp, and System.unique_integer starts low in every BEAM, so test temp names
# like "pe-ch-#{System.unique_integer}" under System.tmp_dir!() collided across BEAMs (two bins both made
# /tmp/pe-ch-41154; the second File.ln_s! failed). Each BEAM gets its own temp root. This runs last:
# data_dir above and the tmp symlink keep using the shared /tmp.
beam_tmp = Path.join(System.tmp_dir!(), "pe-beam-#{System.pid()}")
File.mkdir_p!(beam_tmp)
System.put_env("TMPDIR", beam_tmp)
System.at_exit(fn _ -> File.rm_rf(beam_tmp) end)
