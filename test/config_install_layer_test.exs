defmodule Polianka.ConfigInstallLayerTest do
  use ExUnit.Case, async: false
  alias Polianka.Config
  alias Polianka.Migrate.CLI

  @moduletag :tmp_dir

  setup %{tmp_dir: d} do
    install = Path.join(d, "data/config.toml")
    Application.put_env(:polianka, :config_install_file, install)

    on_exit(fn ->
      Application.delete_env(:polianka, :config_install_file)
      Application.delete_env(:polianka, :user_display_name)
      Config.reload(project: nil, user: nil, install: nil)
    end)

    %{install: install}
  end

  defp put_file(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  test "a key in the install file is read and its source is :install", %{install: f} do
    put_file(f, ~s(user_display_name = "Ann"\n))
    assert :ok = Config.reload(project: nil, user: nil, install: f)
    assert Config.get(:user_display_name) == "Ann"
    assert Config.source(:user_display_name) == :install
  end

  test "the user file beats the install file, which beats the app env", %{install: f, tmp_dir: d} do
    Application.put_env(:polianka, :user_display_name, "FromEnv")
    put_file(f, ~s(user_display_name = "FromInstall"\n))
    assert :ok = Config.reload(project: nil, user: nil, install: f)
    assert Config.get(:user_display_name) == "FromInstall"

    user = Path.join(d, "user.toml")
    put_file(user, ~s(user_display_name = "FromUser"\n))
    assert :ok = Config.reload(project: nil, user: user, install: f)
    assert Config.get(:user_display_name) == "FromUser"
    assert Config.source(:user_display_name) == :user

    assert :ok = Config.reload(project: nil, user: nil, install: nil)
    assert Config.get(:user_display_name) == "FromEnv"
    assert Config.source(:user_display_name) == :app_env
  end

  test "a bad install file is rejected whole and its errors are listed under :install", %{install: f} do
    put_file(f, ~s(user_display_name = "Ann"\nno_such_key = 1\n))
    assert {:error, %{install: [msg]}} = Config.reload(project: nil, user: nil, install: f)
    assert msg =~ "no_such_key: unknown key"
    assert Config.source(:user_display_name) != :install
  end

  test "files/0 lists the install file, which follows POLIANKA_DATA and POLIANKA_HUB_DATA", %{install: f} do
    assert Config.files()[:install] == f
    assert Polianka.Paths.install_config_file(%{"POLIANKA_DATA" => "/srv/hub"}) == "/srv/hub/config.toml"
    assert Polianka.Paths.install_config_file(%{"POLIANKA_HUB_DATA" => "/srv/h2"}) == "/srv/h2/config.toml"
  end

  test "project_root_suggestions as an inline table reaches ProjectRoots.suggestion/1", %{install: f} do
    put_file(f, ~s(project_root_suggestions = { jcode = ["/src/a", "/src/b"], "my topic" = ["/src/c"] }\n))
    assert :ok = Config.reload(project: nil, user: nil, install: f)
    assert Config.get(:project_root_suggestions) == %{"jcode" => ["/src/a", "/src/b"], "my topic" => ["/src/c"]}
    assert Polianka.ProjectRoots.suggestion("jcode") == ["/src/a", "/src/b"]
  end

  describe "config-install" do
    test "writes a valid file, readable at once, mode 0600", %{install: f, tmp_dir: d} do
      src = Path.join(d, "mine.toml")
      put_file(src, ~s(user_display_name = "Ann"\nproject_root_suggestions = { jcode = ["/src/a"] }\n))
      assert {["wrote " <> line], 0} = CLI.run(["config-install", "mine.toml"], %{}, cwd: d)
      assert line == "#{f}: project_root_suggestions, user_display_name"
      assert File.read!(f) == File.read!(src)
      assert Bitwise.band(File.stat!(f).mode, 0o777) == 0o600
      assert Config.get(:user_display_name) == "Ann"
    end

    test "refuses an invalid file and writes nothing", %{install: f, tmp_dir: d} do
      for {text, err} <- [
            {"no_such_key = 1\n", "unknown key"},
            {"user_display_name = 5\n", "expected string"},
            {"user_display_name = \"x\n", "bad string"}
          ] do
        src = Path.join(d, "bad.toml")
        put_file(src, text)
        assert {["config-install: nothing written", msg], 1} = CLI.run(["config-install", src], %{}, [])
        assert msg =~ err
        refute File.exists?(f)
      end

      assert {["config-install: cannot read" <> _], 1} = CLI.run(["config-install", Path.join(d, "none")], %{}, [])
    end

    test "keeps an existing file without --force and replaces it with --force", %{install: f, tmp_dir: d} do
      put_file(f, ~s(user_display_name = "Old"\n))
      src = Path.join(d, "new.toml")
      put_file(src, ~s(user_display_name = "New"\n))
      assert {[_, msg], 1} = CLI.run(["config-install", src], %{}, [])
      assert msg =~ "exists: rerun with --force"
      assert File.read!(f) =~ "Old"
      assert {["wrote " <> _], 0} = CLI.run(["config-install", src, "--force"], %{}, [])
      assert File.read!(f) =~ "New"
    end

    test "is refused from inside a topic", %{tmp_dir: d} do
      assert {[_], 2} = CLI.run(["config-install", Path.join(d, "x")], %{"POLIANKA_TOPIC" => "t"}, [])
    end
  end

  describe "seed_install (first boot with a staged file)" do
    test "writes the staged file when the install file is absent", %{install: f, tmp_dir: d} do
      seed = Path.join(d, "seed.toml")
      put_file(seed, ~s(user_display_name = "Seeded"\n))
      assert {:ok, ^f, ["user_display_name"]} = Config.seed_install(seed)
      assert File.read!(f) == ~s(user_display_name = "Seeded"\n)
      assert Bitwise.band(File.stat!(f).mode, 0o777) == 0o600
      assert Config.get(:user_display_name) == "Seeded"
    end

    test "never overwrites an existing install file", %{install: f, tmp_dir: d} do
      put_file(f, ~s(user_display_name = "Mine"\n))
      seed = Path.join(d, "seed.toml")
      put_file(seed, ~s(user_display_name = "Seeded"\n))
      assert :kept = Config.seed_install(seed)
      assert File.read!(f) == ~s(user_display_name = "Mine"\n)
    end

    test "an invalid or missing staged file writes nothing", %{install: f, tmp_dir: d} do
      seed = Path.join(d, "seed.toml")
      put_file(seed, ~s(no_such_key = 1\n))
      assert {:error, [_ | _]} = Config.seed_install(seed)
      assert {:error, [msg]} = Config.seed_install(Path.join(d, "absent.toml"))
      assert msg =~ "absent.toml"
      refute File.exists?(f)
    end

    test "no seed configured is a no-op" do
      assert :none = Config.seed_install(nil)
    end
  end

  describe "rename_install_keys (human_name became user_display_name)" do
    test "an old key never rejects the layer: the other keys still load", %{install: f} do
      put_file(f, ~s(human_name = "Old"\nproject_root_suggestions = { jcode = ["/a"] }\n))
      assert :ok = Config.reload(project: nil, user: nil, install: f)
      assert Config.get(:project_root_suggestions) == %{"jcode" => ["/a"]}
      assert Config.source(:user_display_name) != :install
    end

    test "rewrites only the old key line, keeps comments and mode 0600, and reloads", %{install: f} do
      text = ~s(# mine\nhuman_name = "Lili"\nproject_root_suggestions = { jcode = ["/a"] }\n)
      put_file(f, text)
      File.chmod!(f, 0o644)

      assert {:ok, ^f, ["human_name -> user_display_name"]} = Config.rename_install_keys(f)
      assert File.read!(f) == String.replace(text, "human_name =", "user_display_name =")
      assert Bitwise.band(File.stat!(f).mode, 0o777) == 0o600
      assert Config.get(:user_display_name) == "Lili"
      assert Config.source(:user_display_name) == :install
      assert :none = Config.rename_install_keys(f)
    end

    test "drops the old line when the new key is already set", %{install: f} do
      put_file(f, ~s(human_name = "Old"\nuser_display_name = "New"\n))
      assert {:ok, ^f, _} = Config.rename_install_keys(f)
      assert File.read!(f) == ~s(user_display_name = "New"\n)
    end

    test "a missing, current or unparsable file is left alone", %{install: f, tmp_dir: d} do
      assert :none = Config.rename_install_keys(Path.join(d, "absent.toml"))
      assert :none = Config.rename_install_keys(nil)
      put_file(f, ~s(user_display_name = "Ann"\n))
      assert :none = Config.rename_install_keys(f)
      put_file(f, ~s(human_name = "x\n))
      assert {:error, [_ | _]} = Config.rename_install_keys(f)
      assert File.read!(f) == ~s(human_name = "x\n)
    end
  end
end
