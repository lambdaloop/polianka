# :replay needs dev/data/replay (a scrubbed copy of live data, see test/replay/replay_test.exs); run with --only replay
exclude = [:e2e, :slow, :bench, :pending_fix, :replay]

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

# `@tag :tmp_dir` puts each test's directory under <project>/tmp. When the checkout is on a network
# mount (NFS) every fsync there costs ~13 ms and stalls for seconds under load (the broker and
# session tests fsync on each write), which made 5 s GenServer calls time out. So `tmp` becomes a
# symlink to local disk, one directory per checkout. A real `tmp` directory is left alone.
tmp = Path.join(File.cwd!(), "tmp")
local = Path.join(System.tmp_dir!(), "polianka-exunit-" <> Base.url_encode64(:crypto.hash(:md5, File.cwd!()), padding: false))

case File.read_link(tmp) do
  {:ok, ^local} ->
    File.mkdir_p!(local)

  {:error, :enoent} ->
    File.mkdir_p!(local)
    _ = File.ln_s(local, tmp)

  _ ->
    :ok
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
