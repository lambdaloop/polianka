defmodule Polianka.Sandbox.ConfigExtraRwTest do
  use ExUnit.Case, async: false

  alias Polianka.Sandbox.Session

  @moduletag :tmp_dir

  defp input(tmp) do
    repo = Path.join(tmp, "myrepo")
    File.mkdir_p!(Path.join(repo, ".git"))
    Session.input(id: "s1", access: %{}, repo: repo, cwd: repo, run: Path.join(tmp, "run"), landlock: nil)
  end

  test "sandbox_extra_rw in the config reaches every session's sandbox input", %{tmp_dir: tmp} do
    refute Map.has_key?(input(tmp), :extra_rw)

    cargo = Path.join(tmp, "cargo-home")
    File.mkdir_p!(cargo)
    Polianka.Config.put_test(:sandbox_extra_rw, [cargo, "", 5, "relative/dir", Path.join(tmp, "missing")])
    assert input(tmp).extra_rw == [cargo]
  end
end
