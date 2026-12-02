defmodule Polianka.Broker.DeleteAuditTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.DeleteAudit

  @moduletag :tmp_dir

  test "measures bytes and files of a tree, a file and a missing path", %{tmp_dir: d} do
    tree = Path.join(d, "tree")
    File.mkdir_p!(Path.join(tree, "sub"))
    File.write!(Path.join(tree, "a"), "12345")
    File.write!(Path.join(tree, "sub/b"), "123")
    one = Path.join(d, "one")
    File.write!(one, "xy")
    gone = Path.join(d, "gone")

    assert [
             %{path: ^tree, size: 8, files: 2},
             %{path: ^one, size: 2, files: 1},
             %{path: ^gone, size: 0, files: 0}
           ] = DeleteAudit.measure([tree, one, gone])
  end

  test "a symlink counts as itself, never as its target", %{tmp_dir: d} do
    target = Path.join(d, "target")
    File.mkdir_p!(target)
    File.write!(Path.join(target, "big"), String.duplicate("x", 1000))
    link = Path.join(d, "link")
    File.ln_s!(target, link)
    assert [%{files: 1, size: s}] = DeleteAudit.measure([link])
    assert s < 1000
  end

  test "human sizes" do
    assert DeleteAudit.human(12) == "12 B"
    assert DeleteAudit.human(2048) == "2.0 KB"
    assert DeleteAudit.human(3 * 1_048_576) == "3.0 MB"
  end
end
