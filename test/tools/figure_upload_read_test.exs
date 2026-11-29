defmodule Polianka.Tools.FigureUploadReadTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Attachments
  alias Polianka.Tools.Hub.EdgeIo

  @moduletag :tmp_dir

  test "B175: a figure upload reads a regular file but not the config dir, a directory or nothing", %{tmp_dir: dir} do
    cfg = Path.join(dir, "cfg")
    File.mkdir_p!(cfg)
    File.write!(Path.join(cfg, "token"), "secret")
    fig = Path.join(dir, "fig.png")
    File.write!(fig, "png")
    ctx = %{config_dir: cfg}

    assert Attachments.readable?(fig, ctx)
    refute Attachments.readable?(Path.join(cfg, "token"), ctx)
    # a symlink into the config dir is followed before the check
    link = Path.join(dir, "link.png")
    File.ln_s!(Path.join(cfg, "token"), link)
    refute Attachments.readable?(link, ctx)
    refute Attachments.readable?(dir, ctx)
    refute Attachments.readable?(Path.join(dir, "missing.png"), ctx)
  end

  test "B175: with a session cwd only its cwd, its repo and its run dir are read", %{tmp_dir: dir} do
    repo = Path.join(dir, "repo")
    tree = Path.join(repo, "dev/worktrees/t1")
    File.mkdir_p!(tree)
    File.write!(Path.join(repo, "a.png"), "x")
    File.write!(Path.join(tree, "b.png"), "x")
    other = Path.join(dir, "elsewhere")
    File.mkdir_p!(other)
    File.write!(Path.join(other, "key"), "secret")
    ctx = %{cwd: tree, run_dir: nil, config_dir: Path.join(dir, "cfg")}

    assert Attachments.readable?(Path.join(tree, "b.png"), ctx)
    assert Attachments.readable?(Path.join(repo, "a.png"), ctx)
    refute Attachments.readable?(Path.join(other, "key"), ctx)
  end

  test "put_attachment answers nil for a path that is not a readable file", %{tmp_dir: dir} do
    assert EdgeIo.put_attachment(dir) == nil
    assert EdgeIo.put_attachment(Path.join(dir, "nope")) == nil
  end
end
