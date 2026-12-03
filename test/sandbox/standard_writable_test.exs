defmodule Polianka.Sandbox.StandardWritableTest do
  @moduledoc "The one standard writable set (`sandbox_extra_rw`): what it grants, what stays out of it."
  use ExUnit.Case, async: false

  alias Polianka.Sandbox
  alias Polianka.Sandbox.Session
  alias Polianka.Sandbox.Standard

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    {tmp, 0} = System.cmd("realpath", [tmp], env: [])
    tmp = String.trim(tmp)
    uh = Path.join(tmp, "uhome")

    for d <-
          ~w(.cargo/registry .cargo/git .cargo/bin .rustup .pixi/bin .cache/huggingface/hub .cache/uv .ssh .gnupg .config/gh .jcode run repo/.git),
        do: File.mkdir_p!(Path.join(uh, d))

    File.mkdir_p!(Path.join(tmp, "run"))
    File.mkdir_p!(Path.join(tmp, "repo/.git"))

    for f <-
          ~w(.cargo/credentials.toml .cargo/config.toml .cache/huggingface/token .netrc .erlang.cookie .jcode/mcp.json),
        do: File.write!(Path.join(uh, f), "x")

    Polianka.Config.put_test(:sandbox_extra_rw, Standard.defaults())
    on_exit(fn -> Polianka.Config.put_test(:sandbox_extra_rw, []) end)
    {:ok, uh: uh, tmp: tmp}
  end

  defp spec(tmp, uh, extra \\ []) do
    Session.input(
      [
        id: "s1",
        access: %{},
        repo: Path.join(tmp, "repo"),
        cwd: Path.join(tmp, "repo"),
        run: Path.join(tmp, "run"),
        home: Path.join(tmp, "jhome"),
        user_home: uh,
        landlock: nil
      ] ++ extra
    )
    |> Map.put(:argv, [])
    |> Sandbox.build()
  end

  defp rw_paths(spec), do: spec.rw
  defp inside?(p, d), do: p == d or String.starts_with?(p, d <> "/")

  test "the default set is cache subfolders only: no tool home or dir above one is writable", %{tmp: tmp, uh: uh} do
    rw = rw_paths(spec(tmp, uh))

    for d <- ~w(.cargo/registry .cargo/git .cache/uv .cache/huggingface/hub),
        do: assert(Path.join(uh, d) in rw)

    # a session could replace these binaries or hooks, which Lili later runs outside the sandbox
    for d <- ~w(.cargo .cargo/bin .cargo/config.toml .rustup .pixi .pixi/bin .local/share/uv .cache .cache/huggingface),
        do: refute(Enum.any?(rw, &inside?(Path.join(uh, d), &1)), "#{d} must not be writable")

    refute Path.join(uh, ".cache/pip") in rw, "a missing dir is not created or bound"
    refute uh in rw
  end

  test "protected files stay read-only overlays inside a writable dir, existing or not", %{tmp: tmp, uh: uh} do
    File.rm!(Path.join(uh, ".cargo/config.toml"))
    Polianka.Config.put_test(:sandbox_extra_rw, ["~/.cargo", "~/.cache/huggingface"])
    s = spec(tmp, uh)

    for rel <-
          ~w(.cargo/credentials .cargo/credentials.toml .cargo/config .cargo/config.toml .cache/huggingface/token .cache/huggingface/stored_tokens) do
      assert Path.join(uh, rel) in s.ro_overlays, "#{rel} must be a read-only overlay"
    end

    assert File.exists?(Path.join(uh, ".cargo/config.toml")), "an absent protected file is created so its overlay binds"
  end

  test "secrets and state outside the set are never writable", %{tmp: tmp, uh: uh} do
    rw = rw_paths(spec(tmp, uh))

    for d <- ~w(.ssh .gnupg .config/gh .netrc .jcode .erlang.cookie .git-credentials) do
      refute Enum.any?(rw, &inside?(&1, Path.join(uh, d))), "#{d} must not be writable"
    end

    refute Enum.any?(rw, &inside?(Path.join(uh, ".ssh"), &1)), "no writable parent of ~/.ssh"
  end

  test "a set value replaces the defaults and [] turns the set off", %{tmp: tmp, uh: uh} do
    Polianka.Config.put_test(:sandbox_extra_rw, ["~/.cargo"])
    rw = rw_paths(spec(tmp, uh))
    assert Path.join(uh, ".cargo") in rw
    refute Path.join(uh, ".cache") in rw

    Polianka.Config.put_test(:sandbox_extra_rw, [])
    rw = rw_paths(spec(tmp, uh))
    refute Enum.any?(rw, &inside?(&1, Path.join(uh, ".cargo")))
    refute Enum.any?(rw, &inside?(&1, Path.join(uh, ".cache")))
  end

  test "the session gets a private runtime dir and its own erlang cookie, not the hub's", %{tmp: tmp, uh: uh} do
    cookie = Path.join(tmp, "run/erlang.cookie")
    File.write!(cookie, "private")
    s = spec(tmp, uh)
    argv = Enum.join(s.argv, " ")

    assert Enum.any?(s.mkdir, &(Path.basename(&1) == "xdg-runtime"))
    assert argv =~ "XDG_RUNTIME_DIR"
    assert Enum.any?(s.binds, &(&1[:dst] == Path.join(uh, ".erlang.cookie") and &1[:src] == cookie))

    refute Enum.any?(
             s.binds,
             &(&1[:op] == "ro-bind" and &1[:dst] == Path.join(uh, ".erlang.cookie") and &1[:src] != cookie)
           )
  end

  test "without a private cookie file the hub cookie is masked with /dev/null", %{tmp: tmp, uh: uh} do
    s = spec(tmp, uh)
    assert Enum.any?(s.binds, &(&1[:dst] == Path.join(uh, ".erlang.cookie") and &1[:src] == "/dev/null"))
  end

  test "loopback works: host net by default, a private net with loopback proxy exemption under egress", %{
    tmp: tmp,
    uh: uh
  } do
    assert "--share-net" in spec(tmp, uh).argv

    {args, env, _} = Polianka.Egress.sandbox_args(%{}, "/r/egress.sock")
    assert "--unshare-net" in args
    assert {"no_proxy", "localhost,127.0.0.1,::1"} in env
  end
end
