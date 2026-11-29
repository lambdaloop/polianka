defmodule Polianka.BootConfigTest do
  use ExUnit.Case, async: false

  alias Polianka.Config

  @moduletag :tmp_dir

  setup do
    old = Application.get_env(:polianka, :config_user_file)

    on_exit(fn ->
      Application.put_env(:polianka, :config_user_file, old)
      Config.reload(project: nil, user: nil)
    end)
  end

  test "boot_config reads the config files so boot-time reads see them", %{tmp_dir: dir} do
    user = Path.join(dir, "config.toml")
    File.write!(user, "ack_clear_ms = 4321\n")
    Application.put_env(:polianka, :config_user_file, user)

    assert Config.get(:ack_clear_ms) != 4321
    assert :ok = Polianka.Application.boot_config()
    assert Config.get(:ack_clear_ms) == 4321
  end

  test "a rejected file is logged, not raised", %{tmp_dir: dir} do
    user = Path.join(dir, "config.toml")
    File.write!(user, "ack_clear_ms = \"not a number\"\n")
    Application.put_env(:polianka, :config_user_file, user)

    log = ExUnit.CaptureLog.capture_log(fn -> Polianka.Application.boot_config() end)
    assert log =~ "config files rejected at boot"
  end
end
