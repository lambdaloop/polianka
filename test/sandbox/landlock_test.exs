defmodule Polianka.Sandbox.LandlockTest do
  @moduledoc """
  Runs priv/bin/polianka-exec for real against ext4 (/tmp) and NFS (var/ll-test),
  both directly and inside an unprivileged bwrap user namespace.
  """
  use ExUnit.Case, async: false

  @root Path.expand("../..", __DIR__)
  @bin Path.join(@root, "priv/bin/polianka-exec")
  @bwrap System.find_executable("bwrap")

  # /tmp is read-only inside some outer sandboxes; then the ext4 case cannot run here
  @tmp_ok (fn p -> File.write(p, "") == :ok and File.rm(p) == :ok end).(
            "/tmp/.ll-probe-#{System.unique_integer([:positive])}"
          )

  @fs [tmp: "/tmp", nfs: Path.join(@root, "var/ll-test")]

  setup_all do
    {out, rc} = System.cmd("make", ["-s", "-C", Path.join(@root, "native/polianka_exec")], stderr_to_stdout: true)
    if rc != 0, do: raise("make polianka-exec failed: #{out}")
    {abi, _} = System.cmd(@bin, ["--verbose", "--", "true"], stderr_to_stdout: true)

    cond do
      abi =~ "UNSANDBOXED" -> {:ok, skip: "Landlock unavailable"}
      true -> {:ok, skip: nil}
    end
  end

  setup ctx do
    if ctx[:skip], do: {:skip, ctx.skip}, else: :ok
  end

  defp wrappers do
    base = [plain: fn _dir -> [] end]

    if @bwrap,
      do:
        base ++
          [
            bwrap: fn dir ->
              [@bwrap, "--ro-bind", "/", "/", "--dev", "/dev", "--bind", dir, dir, "--unshare-user", "--unshare-pid"]
            end
          ],
      else: base
  end

  defp mkroot(base) do
    dir = Path.join(base, "ll-#{System.unique_integer([:positive])}")
    for d <- ~w(nd rw ro nx), do: File.mkdir_p!(Path.join(dir, d))
    File.write!(Path.join(dir, "nd/e"), "hi\n")
    File.write!(Path.join(dir, "nd/e2"), "keep\n")
    File.mkdir_p!(Path.join(dir, "nd/sub"))
    File.write!(Path.join(dir, "nd/sub/f"), "x")
    File.write!(Path.join(dir, "nx/s.sh"), "#!/bin/sh\necho ran\n")
    File.chmod!(Path.join(dir, "nx/s.sh"), 0o755)
    dir
  end

  defp run(wrap, dir, extra, cmd) do
    argv =
      wrap.(dir) ++
        [@bin, "--nodelete", "#{dir}/nd", "--rw", "#{dir}/rw", "--ro", "#{dir}/ro", "--noexec", "#{dir}/nx"] ++
        extra ++ ["--", "sh", "-c", cmd]

    {out, rc} = System.cmd(hd(argv), tl(argv), stderr_to_stdout: true)
    {rc, out}
  end

  defp ok!(r, label), do: assert(match?({0, _}, r), "#{label} should succeed: #{inspect(r)}")

  defp denied!({rc, out} = r, label) do
    assert rc != 0, "#{label} should fail: #{inspect(r)}"
    assert out =~ ~r/Permission denied|Operation not permitted|EACCES|EPERM/i, "#{label}: wrong error #{inspect(r)}"
  end

  for {fs, base} <- @fs, w <- [:plain, :bwrap] do
    @tag fs: fs, wrap: w, bwrap: w == :bwrap
    if fs == :tmp and not @tmp_ok, do: @tag(skip: "/tmp is not writable here")

    test "filesystem profiles on #{fs} (#{w})", %{fs: _} do
      base = unquote(base)
      wrap = Keyword.get(wrappers(), unquote(w)) || flunk("bwrap missing")
      File.mkdir_p!(base)
      dir = mkroot(base)
      on_exit(fn -> File.rm_rf(dir) end)
      r = &run(wrap, dir, [], &1)
      py = fn code -> r.("python3 -c \"#{code}\"") end

      ok!(r.("echo n > #{dir}/nd/new"), "nodelete create")
      ok!(r.("echo a >> #{dir}/nd/e"), "nodelete append")
      assert File.read!("#{dir}/nd/e") == "hi\na\n"
      ok!(r.("mkdir #{dir}/nd/d2 && ln -s e #{dir}/nd/l"), "nodelete mkdir/symlink")
      denied!(r.("rm #{dir}/nd/e"), "nodelete rm")
      denied!(r.("echo t > #{dir}/nd/e"), "nodelete O_TRUNC")
      denied!(py.("open('#{dir}/nd/e','w')"), "nodelete python open w")
      denied!(py.("import os; os.rename('#{dir}/nd/new','#{dir}/nd/e')"), "nodelete rename over")
      denied!(py.("import shutil; shutil.rmtree('#{dir}/nd/sub')"), "nodelete rmtree")
      denied!(r.("mv #{dir}/nd/e2 #{dir}/rw/"), "nodelete mv out")
      denied!(r.("rmdir #{dir}/nd/d2"), "nodelete rmdir")
      assert File.read!("#{dir}/nd/e") == "hi\na\n"
      assert File.exists?("#{dir}/nd/sub/f") and File.exists?("#{dir}/nd/e2")

      ok!(
        r.(
          "cd #{dir}/rw && echo a > a && echo b > a && mv a b && mkdir d && mv b d/ && " <>
            "python3 -c \"import shutil; shutil.rmtree('d')\" && touch t && rm t"
        ),
        "rw everything"
      )

      denied!(r.("touch #{dir}/ro/x"), "ro write")
      ok!(r.("ls #{dir}/ro"), "ro read")
      ok!(r.("cat #{dir}/nx/s.sh"), "noexec read")
      denied!(r.("#{dir}/nx/s.sh"), "noexec exec")
      denied!(r.("touch #{dir}/outside"), "unlisted write")
    end
  end

  defp listen do
    {:ok, s} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(s)
    {s, port}
  end

  defp connect_cmd(port),
    do: "python3 -c \"import socket; socket.create_connection(('127.0.0.1', #{port}), 2); print('connected')\""

  for w <- [:plain, :bwrap] do
    @tag wrap: w, bwrap: w == :bwrap
    test "tcp connect rules (#{w})" do
      wrap = Keyword.get(wrappers(), unquote(w)) || flunk("bwrap missing")
      dir = mkroot(if @tmp_ok, do: "/tmp", else: @fs[:nfs])
      on_exit(fn -> File.rm_rf(dir) end)
      {s1, denied} = listen()
      {s2, allowed} = listen()
      on_exit(fn -> :gen_tcp.close(s1) && :gen_tcp.close(s2) end)

      ok!(run(wrap, dir, [], connect_cmd(denied)), "no net rules")

      denied!(
        run(wrap, dir, ["--deny-tcp-connect", "#{denied}", "--deny-tcp-connect", "22"], connect_cmd(denied)),
        "deny port"
      )

      ok!(run(wrap, dir, ["--deny-tcp-connect", "#{denied}"], connect_cmd(allowed)), "other port")

      deny_all = ["--net-default", "deny", "--allow-tcp-connect", "#{allowed}"]
      ok!(run(wrap, dir, deny_all, connect_cmd(allowed)), "allow-listed port")
      denied!(run(wrap, dir, deny_all, connect_cmd(denied)), "default-deny port")
    end
  end

  test "--require-abi fails closed" do
    {_out, rc} = System.cmd(@bin, ["--require-abi", "99", "--", "true"], stderr_to_stdout: true)
    assert rc == 126
    assert {_, 0} = System.cmd(@bin, ["--require-abi", "4", "--", "true"])
  end

  test "--scope-signals blocks signalling a process outside the domain" do
    sleeper = Port.open({:spawn, "sleep 30"}, [])
    {:os_pid, pid} = Port.info(sleeper, :os_pid)
    on_exit(fn -> System.cmd("kill", ["#{pid}"]) end)
    {_, rc} = System.cmd(@bin, ["--scope-signals", "--", "kill", "-0", "#{pid}"], stderr_to_stdout: true)
    assert rc != 0
    assert {_, 0} = System.cmd(@bin, ["--", "kill", "-0", "#{pid}"])
  end

  # CUDA and python multiprocessing both need these inside a session (GPU error 304, no /dev/shm)
  test "default rules let a process name its threads under /proc and use /dev/shm" do
    probe = "import os; os.close(os.open('/proc/self/comm', os.O_WRONLY | os.O_TRUNC))"
    {_, outer} = System.cmd("python3", ["-c", probe], stderr_to_stdout: true)

    if outer != 0 do
      IO.puts("skipped: an outer sandbox already denies /proc/self writes")
    else
      shm = "/dev/shm/pe-ll-#{System.unique_integer([:positive])}"

      code =
        "import os; os.close(os.open('/proc/self/task/%d/comm' % os.getpid(), os.O_WRONLY | os.O_CREAT | os.O_TRUNC)); open('#{shm}', 'w').write('x'); os.remove('#{shm}'); print('ok')"

      {out, rc} = System.cmd(@bin, ["--", "python3", "-c", code], stderr_to_stdout: true)
      assert {rc, String.trim(out)} == {0, "ok"}, out
      # the broad write rights are scoped: /proc grants nothing outside it
      {out, rc} = System.cmd(@bin, ["--", "sh", "-c", "echo x > /etc/pe-denied"], stderr_to_stdout: true)
      assert rc != 0 and out =~ ~r/denied|not permitted/i
    end
  end

  @tag :bench
  test "exec overhead" do
    n = 200
    t = fn argv -> :timer.tc(fn -> for _ <- 1..n, do: System.cmd(hd(argv), tl(argv)) end) |> elem(0) end
    # exec from local disk: loading the binary itself from NFS costs ~8 ms
    local = Path.join(System.tmp_dir!(), "polianka-exec-bench")
    File.cp!(@bin, local)
    File.chmod!(local, 0o755)
    base = t.(["/bin/true"])
    ll = t.([local, "--nodelete", "/tmp", "--rw", System.tmp_dir!(), "--", "/bin/true"])
    over_ms = (ll - base) / n / 1000
    IO.puts("polianka-exec overhead: #{Float.round(over_ms, 3)} ms/exec")
    assert over_ms < 5
  end
end
