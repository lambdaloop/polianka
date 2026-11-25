defmodule Polianka.TestPaths do
  @moduledoc """
  `@tag :tmp_dir` directories live under `tmp/`, which `test/test_helper.exs` links to local disk.
  Code that resolves symlinks (the broker, the access judge, attachment paths) then sees the real
  path, so tests that compare paths take the resolved spelling from here.
  """

  @doc "The path with every symlink resolved."
  def real(path) do
    {out, 0} = System.cmd("realpath", [path])
    String.trim(out)
  end
end
