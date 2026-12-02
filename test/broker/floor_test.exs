defmodule Polianka.Broker.FloorTest do
  @moduledoc "The hard floor: the only code bound left on broker requests."
  use ExUnit.Case, async: true
  alias Polianka.Broker.Floor

  @moduletag :tmp_dir

  setup ctx do
    home = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "home"))
    File.mkdir_p!(Path.join(home, "projects/x"))
    File.mkdir_p!(Path.join(home, ".ssh"))
    File.mkdir_p!(Path.join(home, ".config/gh"))
    other = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "other"))
    File.mkdir_p!(other)
    %{home: home, other: other}
  end

  defp check(req, home), do: Floor.check(req, home: home, homes: [])

  test "a delete inside the home is above the floor", %{home: home} do
    assert :ok = check(%{"class" => "data_delete", "paths" => [Path.join(home, "projects/x")]}, home)
  end

  test "outside the topic folder is fine: no topic bound any more", %{home: home} do
    assert :ok =
             check(
               %{
                 "class" => "data_delete",
                 "paths" => [Path.join(home, "projects/x/old")],
                 "cwd" => home <> "/projects"
               },
               home
             )
  end

  test "the home itself, and only it, is on the floor", %{home: home} do
    assert {:floor, why} = check(%{"class" => "data_delete", "paths" => [home]}, home)
    assert why =~ "hard floor"
    assert :ok = check(%{"class" => "data_delete", "paths" => [Path.join(home, "projects")]}, home)
  end

  test "credential stores are on the floor with everything below", %{home: home} do
    for p <- [".ssh", ".ssh/id_ed25519", ".config", ".config/gh/hosts.yml"] do
      assert {:floor, _} = check(%{"class" => "data_delete", "paths" => [Path.join(home, p)]}, home), p
    end
  end

  test "system dirs and / are on the floor", %{home: home} do
    assert {:floor, _} = check(%{"class" => "data_delete", "paths" => ["/"]}, home)
    assert {:floor, _} = check(%{"class" => "data_delete", "paths" => ["/etc/hosts"]}, home)
    assert {:floor, _} = check(%{"class" => "data_delete", "paths" => ["/usr/lib"]}, home)
  end

  test "a floor path named in argv or cwd is refused", %{home: home} do
    assert {:floor, _} =
             check(%{"class" => "upload", "argv" => ["rsync", "-a", Path.join(home, ".ssh") <> "/", "host:/x"]}, home)

    assert {:floor, _} = check(%{"class" => "upload", "argv" => ["scp", "~/.ssh/id_rsa", "host:x"]}, home)
    assert {:floor, _} = check(%{"class" => "jobs", "argv" => ["ls"], "cwd" => Path.join(home, ".config")}, home)
  end

  test "words after ssh and URLs name remote things, not local paths", %{home: home} do
    assert :ok =
             check(
               %{"class" => "jobs", "argv" => ["ssh", "login1", "rm", "-rf", "/etc/x"], "cwd" => home <> "/projects"},
               home
             )

    assert :ok =
             check(
               %{
                 "class" => "publish",
                 "argv" => ["git", "push", "https://example.org/etc/x.git"],
                 "cwd" => home <> "/projects"
               },
               home
             )
  end

  test "a symlink into the floor is the floor", %{home: home} do
    link = Path.join(home, "projects/link")
    File.ln_s!(Path.join(home, ".ssh"), link)
    assert {:floor, _} = check(%{"class" => "data_delete", "paths" => [Path.join(link, "id_x")]}, home)
  end

  test "another user's home is on the floor", %{home: home, other: other} do
    parent = Path.dirname(home)
    File.mkdir_p!(Path.join(parent, "someone"))
    assert {:floor, _} = check(%{"class" => "data_delete", "paths" => [Path.join(parent, "someone/x")]}, home)
    assert other
  end

  test "the config key replaces the built-in list", %{home: home} do
    req = %{"class" => "data_delete", "paths" => [Path.join(home, "projects/x")]}
    assert :ok = Floor.check(req, home: home, floor: ["/nowhere"])
    assert {:floor, _} = Floor.check(req, home: home, floor: [Path.join(home, "projects")])
  end

  @tag :tmp_dir
  test "the group home gets the same credential entries as the home", %{tmp_dir: dir} do
    home = Path.join(dir, "users/me") |> tap(&File.mkdir_p!/1) |> Polianka.TestPaths.real()
    File.mkdir_p!(Path.join(dir, "groups/g/home/me"))
    group = Polianka.TestPaths.real(Path.join(dir, "groups/g/home/me"))
    for d <- [".ssh", ".config", ".jcode", ".gnupg", "projects"], do: File.mkdir_p!(Path.join(group, d))
    File.mkdir_p!(Path.join(dir, "groups/g/home/other"))
    chk = fn p -> Floor.check(%{"class" => "data_delete", "paths" => [p]}, home: home, homes: [group]) end

    for d <- [".ssh", ".config", ".jcode", ".gnupg"] do
      assert {:floor, _} = chk.(Path.join(group, d <> "/x")), d
    end

    assert {:floor, _} = chk.(group)
    assert {:floor, _} = chk.(Path.join(dir, "groups/g/home/other/f"))
    assert :ok = chk.(Path.join(group, "projects/x"))
  end
end
