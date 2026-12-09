defmodule Polianka.Worktrees.GitFailureTextTest do
  use ExUnit.Case, async: true

  alias Polianka.Worktrees.Git

  setup do
    base = Path.join(System.tmp_dir!(), "pe_failure_text_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, base: base}
  end

  defp enoent(path), do: %ErlangError{original: {:enoent, String.to_charlist(path)}}

  test "a git call whose release dir is gone says so, not a bare enoent", %{base: base} do
    rel = Path.join(base, "releases/a4b0613c-20261209004807")
    path = Path.join(rel, "lib/muontrap-1.8.0/priv/muontrap")

    assert Git.failure_text(enoent(path)) == "release dir removed, restart node: #{rel}"
  end

  test "a release dir that still exists keeps the Erlang error text", %{base: base} do
    rel = Path.join(base, "releases/965ddd51-20261209031649")
    File.mkdir_p!(rel)
    path = Path.join(rel, "lib/muontrap-1.8.0/priv/muontrap")

    text = Git.failure_text(enoent(path))
    assert text =~ "enoent"
    refute text =~ "release dir removed"
  end

  test "an enoent outside any release keeps the Erlang error text", %{base: base} do
    text = Git.failure_text(enoent(Path.join(base, "bin/git")))
    assert text =~ "enoent"
    refute text =~ "release dir removed"
  end

  test "other exceptions keep their message" do
    e = %ErlangError{original: :badarg}
    assert Git.failure_text(e) == Exception.message(e)
  end
end
