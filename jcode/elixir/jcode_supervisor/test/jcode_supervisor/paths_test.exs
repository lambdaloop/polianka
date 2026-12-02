defmodule JcodeSupervisor.PathsTest do
  use ExUnit.Case, async: false

  alias JcodeSupervisor.Paths

  setup do
    base = Path.join(System.tmp_dir!(), "jsup-paths-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    saved = for var <- ["JCODE_RUNTIME_DIR", "XDG_RUNTIME_DIR"], do: {var, System.get_env(var)}

    on_exit(fn ->
      for {var, value} <- saved, do: if(value, do: System.put_env(var, value), else: System.delete_env(var))
      File.chmod(Path.join(base, "ro"), 0o700)
      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  test "JCODE_RUNTIME_DIR comes before XDG_RUNTIME_DIR, then /tmp" do
    System.put_env("JCODE_RUNTIME_DIR", "/a")
    System.put_env("XDG_RUNTIME_DIR", "/b")
    assert [a, b, tmp] = Paths.runtime_roots()
    assert {a, b} == {"/a", "/b"}
    assert tmp =~ ~r{^/tmp/jcode-}
    assert Paths.runtime_root() == "/a"

    System.put_env("JCODE_RUNTIME_DIR", "")
    System.delete_env("XDG_RUNTIME_DIR")
    assert [tmp] == Paths.runtime_roots()
  end

  test "a read-only root is skipped for the next one (hub sandbox: XDG_RUNTIME_DIR read-only)", %{base: base} do
    ro = Path.join(base, "ro")
    rw = Path.join(base, "rw")
    File.mkdir_p!(ro)
    File.chmod!(ro, 0o500)

    assert {:ok, {dir, sock}} = Paths.create_server_dir_in([ro, rw], "srv_test")
    assert dir == Path.join(rw, "jcode-srv_test")
    assert sock == Path.join(dir, "supervisor.sock")
    refute File.exists?(Path.join(ro, "jcode-srv_test"))
  end

  test "the last error is returned when no root works", %{base: base} do
    ro = Path.join(base, "ro")
    File.mkdir_p!(ro)
    File.chmod!(ro, 0o500)
    assert {:error, {^ro, :eacces}} = Paths.create_server_dir_in([ro], "srv_test")
  end
end
