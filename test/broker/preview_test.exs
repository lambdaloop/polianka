defmodule Polianka.Broker.PreviewTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Polianka.Broker.Preview

  defp fake_git(map), do: fn _dir, args -> Map.get(map, args, {:error, :unknown}) end

  test "delete: size, files, mtime, git state and the other topic's folder", %{tmp_dir: tmp} do
    dir = Path.join(tmp, "topics/other/data")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "a"), "12345")
    File.write!(Path.join(dir, "b"), "123")

    git =
      fake_git(%{
        ["rev-parse", "--show-toplevel"] => {:ok, "#{dir}\n"},
        ["status", "--porcelain", "--", dir] => {:ok, " M a\n?? b\n"},
        ["rev-list", "--count", "HEAD", "--not", "--remotes"] => {:ok, "2\n"}
      })

    r = %{
      "class" => "data_delete",
      "paths" => [dir],
      "argv" => ["rm", "-rf", "--", dir],
      "cwd" => tmp,
      "topic" => "mine"
    }

    p =
      Preview.build(r,
        git: git,
        topic_folders: %{"mine" => Path.join(tmp, "topics/mine"), "other" => Path.join(tmp, "topics/other")},
        floor: ["/etc"]
      )

    assert [
             %{
               "size" => 8,
               "files" => 2,
               "other_topic" => "other",
               "git" => %{"dirty" => 2, "unpushed" => 2},
               "mtime" => m
             }
           ] =
             p["items"]

    assert is_integer(m) and m > 0
    assert p["floor"] == ["/etc"]

    text = Enum.join(Preview.lines(Map.merge(r, %{"preview" => p})), "\n")
    assert text =~ "Deletes for good (no trash, no undo)"
    assert text =~ "8 B, 2 files"
    assert text =~ "2 uncommitted change(s), 2 unpushed commit(s)"
    assert text =~ "lies in the folder of another topic (other)"
    assert text =~ "Not on the hard floor (checked: /etc)"
  end

  test "delete: a clean repo and no repo are said plainly", %{tmp_dir: tmp} do
    f = Path.join(tmp, "f")
    File.write!(f, "x")
    r = %{"class" => "data_delete", "paths" => [f], "argv" => [], "cwd" => tmp, "topic" => "t"}
    p = Preview.build(r, git: fake_git(%{}))
    assert [%{"git" => nil, "other_topic" => nil}] = p["items"]
    assert Enum.join(Preview.lines(Map.put(r, "preview", p)), "\n") =~ "no git repo around it"
  end

  test "upload: what would go, and that the destination is not contacted", %{tmp_dir: tmp} do
    src = Path.join(tmp, "out")
    File.mkdir_p!(src)
    File.write!(Path.join(src, "r1.csv"), "abc")
    File.write!(Path.join(src, "r2.csv"), "de")

    r = %{
      "class" => "upload",
      "paths" => [src],
      "argv" => ["rsync", "-a", src, "host:/data/"],
      "cwd" => tmp,
      "topic" => "t"
    }

    p = Preview.build(r, [])
    assert %{"upload" => %{"files" => 2, "size" => 5, "listing" => [_, _]}} = p
    text = Enum.join(Preview.lines(Map.put(r, "preview", p)), "\n")
    assert text =~ "2 files"
    assert text =~ "destination is not contacted"
    assert text =~ "r1.csv"
  end

  test "publish: branch, remote and the commit range", %{tmp_dir: tmp} do
    git =
      fake_git(%{
        ["rev-parse", "--verify", "-q", "refs/remotes/origin/main"] => {:ok, "abc\n"},
        ["log", "--oneline", "-n", "10", "origin/main..main"] => {:ok, "c2 two\nc1 one\n"},
        ["rev-list", "--count", "origin/main..main"] => {:ok, "2\n"},
        ["remote", "get-url", "origin"] => {:ok, "git@host:x.git\n"}
      })

    r = %{
      "class" => "publish",
      "paths" => [],
      "argv" => ["git", "push", "--force", "origin", "main"],
      "cwd" => tmp,
      "topic" => "t"
    }

    p = Preview.build(r, git: git)
    assert %{"publish" => %{"remote" => "origin", "force" => true, "branches" => ["main"], "ranges" => [rg]}} = p
    assert %{"range" => "origin/main..main", "count" => 2, "log" => ["c2 two", "c1 one"]} = rg
    text = Enum.join(Preview.lines(Map.put(r, "preview", p)), "\n")
    assert text =~ "FORCE-pushes branch main to origin"
    assert text =~ "refs/polianka-backup"
    assert text =~ "c2 two"
  end

  test "no preview, no lines" do
    assert Preview.lines(%{"class" => "upload"}) == []
  end
end
