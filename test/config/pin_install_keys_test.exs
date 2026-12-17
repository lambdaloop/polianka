defmodule Polianka.Config.PinInstallKeysTest do
  # hub boot keeps an existing install's LSF behaviour once job_scheduler exists (default none)
  use ExUnit.Case, async: false
  alias Polianka.Config

  @moduletag :tmp_dir

  setup %{tmp_dir: d} do
    f = Path.join(d, "data/config.toml")
    File.mkdir_p!(Path.dirname(f))
    Application.put_env(:polianka, :config_install_file, f)

    on_exit(fn ->
      Application.delete_env(:polianka, :config_install_file)
      Config.reload(project: nil, user: nil, install: nil)
    end)

    %{f: f}
  end

  test "a file without job_scheduler gets lsf and the example host, once", %{f: f} do
    File.write!(f, ~s(user_display_name = "Lili"))
    assert {:ok, ^f, ["job_scheduler", "job_host_example"]} = Config.pin_install_keys(f)

    assert File.read!(f) ==
             ~s(user_display_name = "Lili"\njob_scheduler = "lsf"\njob_host_example = "login1.int.janelia.org"\n)

    assert Config.get(:job_scheduler) == "lsf"
    assert Config.source(:job_scheduler) == :install
    assert File.stat!(f).mode |> Bitwise.band(0o777) == 0o600
    assert Config.pin_install_keys(f) == :none
  end

  test "keys go above the first table header, so a full TOML reader also sees them top-level", %{f: f} do
    File.write!(f, ~s(# hub settings\n\n[hub]\nuser_display_name = "Lili"\n))
    assert {:ok, ^f, _} = Config.pin_install_keys(f)
    text = File.read!(f)
    {pin, _} = :binary.match(text, "job_scheduler")
    {hdr, _} = :binary.match(text, "[hub]")
    assert pin < hdr
    assert Config.get(:user_display_name) == "Lili"
  end

  test "a set example host is kept", %{f: f} do
    File.write!(f, ~s(job_host_example = "head1"\n))
    assert {:ok, ^f, ["job_scheduler"]} = Config.pin_install_keys(f)
    assert File.read!(f) =~ ~s(job_host_example = "head1")
    refute File.read!(f) =~ "janelia"
  end

  test "a file that sets job_scheduler, or no file, is left alone", %{f: f} do
    assert Config.pin_install_keys(f) == :none
    assert Config.pin_install_keys(nil) == :none
    File.write!(f, ~s(job_scheduler = "none"\n))
    assert Config.pin_install_keys(f) == :none
    assert File.read!(f) == ~s(job_scheduler = "none"\n)
  end

  test "a bad file is reported and left as it was", %{f: f} do
    File.write!(f, "this is = = not toml\n")
    assert {:error, [_ | _]} = Config.pin_install_keys(f)
    assert File.read!(f) == "this is = = not toml\n"
  end

  test "job_scheduler is refused in the project file and checked for its value", %{tmp_dir: d} do
    p = Path.join(d, ".polianka.toml")
    File.write!(p, ~s(job_scheduler = "lsf"\n))
    assert {:error, %{project: msgs}} = Config.reload(project: p, user: nil, install: nil)
    assert Enum.any?(msgs, &(&1 =~ "not settable in the project file"))
    u = Path.join(d, "user.toml")
    File.write!(u, ~s(job_scheduler = "pbs"\n))
    assert {:error, %{user: msgs}} = Config.reload(project: nil, user: u, install: nil)
    assert Enum.any?(msgs, &(&1 =~ "lsf, none"))
  end
end
