defmodule Polianka.FsTest do
  use ExUnit.Case, async: false

  alias Polianka.Fs

  setup do
    d = Path.join(System.tmp_dir!(), "pe-fs-#{System.unique_integer([:positive])}")
    File.mkdir_p!(d)
    on_exit(fn -> File.rm_rf(d) end)
    {:ok, d: d}
  end

  test "mkdir_p makes missing levels, is idempotent and reports a file in the way", %{d: d} do
    deep = Path.join([d, "a", "b", "c"])
    assert Fs.mkdir_p(deep) == :ok
    assert File.dir?(deep)
    assert Fs.mkdir_p(deep) == :ok
    assert Fs.mkdir_p!(deep) == :ok
    File.write!(Path.join(d, "file"), "x")
    assert {:error, _} = Fs.mkdir_p(Path.join([d, "file", "sub"]))
    assert_raise File.Error, fn -> Fs.mkdir_p!(Path.join([d, "file", "sub"])) end
  end

  test "read, write, rename, ls and read_link match File", %{d: d} do
    f = Path.join(d, "f.txt")
    assert Fs.read(f) == {:error, :enoent}
    assert Fs.write(f, "hello") == :ok
    assert Fs.read(f) == {:ok, "hello"}
    assert Fs.write!(f, "again") == :ok
    assert Fs.read(f) == {:ok, "again"}
    g = Path.join(d, "g.txt")
    assert Fs.rename(f, g) == :ok
    assert Fs.rename(f, g) == {:error, :enoent}
    assert {:ok, names} = Fs.ls(d)
    assert Enum.sort(names) == Enum.sort(File.ls!(d))
    assert Enum.all?(names, &is_binary/1)
    assert Fs.ls(Path.join(d, "nope")) == {:error, :enoent}
    l = Path.join(d, "link")
    File.ln_s("g.txt", l)
    assert Fs.read_link(l) == {:ok, "g.txt"}
    assert {:error, _} = Fs.read_link(g)
  end

  test "type, dir?, regular? and exists?", %{d: d} do
    f = Path.join(d, "f")
    File.write!(f, "x")
    assert Fs.type(d) == :directory
    assert Fs.type(f) == :regular
    assert Fs.type(Path.join(d, "none")) == {:error, :enoent}
    assert Fs.dir?(d) and not Fs.dir?(f)
    assert Fs.regular?(f) and not Fs.regular?(d)
    assert Fs.exists?(f) and Fs.exists?(d) and not Fs.exists?(Path.join(d, "none"))
  end

  test "a slow file_server does not delay Fs calls" do
    # park the VM's file server behind a long call: File.* waits, Fs.* does not
    fs = Process.whereis(:file_server_2)
    :erlang.suspend_process(fs)

    try do
      {us, :ok} = :timer.tc(fn -> if Fs.dir?("/tmp"), do: :ok end)
      assert us < 500_000
      t = Task.async(fn -> File.stat("/tmp") end)
      assert Task.yield(t, 300) == nil
      :erlang.resume_process(fs)
      assert {:ok, _} = Task.await(t)
    catch
      kind, reason ->
        :erlang.resume_process(fs)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  test "stat gives type, size and posix mtime like File.stat, and copy copies one file", %{d: d} do
    f = Path.join(d, "f")
    File.write!(f, "hello")
    assert {:ok, %{type: :regular, size: 5, mtime: m}} = Fs.stat(f)
    assert {:ok, %{mtime: ^m}} = File.stat(f, time: :posix)
    assert {:ok, %{type: :directory}} = Fs.stat(d)
    assert Fs.stat(Path.join(d, "none")) == {:error, :enoent}
    g = Path.join(d, "g")
    assert {:ok, 5} = Fs.copy(f, g)
    assert File.read!(g) == "hello"
    assert {:error, :enoent} = Fs.copy(Path.join(d, "none"), Path.join(d, "h"))
  end

  test "stat and copy do not wait for a parked file_server", %{d: d} do
    f = Path.join(d, "f")
    File.write!(f, "x")
    fs = Process.whereis(:file_server_2)
    :erlang.suspend_process(fs)

    try do
      assert {:ok, %{size: 1}} = Fs.stat(f)
      assert {:ok, 1} = Fs.copy(f, Path.join(d, "g"))
    after
      :erlang.resume_process(fs)
    end
  end
end
