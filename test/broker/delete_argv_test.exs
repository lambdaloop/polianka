defmodule Polianka.Broker.DeleteArgvTest do
  @moduledoc """
  A data_delete run binds each listed dir through its parent, not on its own: a dir bound on its own is a
  mountpoint and rmdir of it fails with EBUSY even when it is empty. Unlisted siblings stay read-only.
  """
  use ExUnit.Case, async: true
  alias Polianka.Broker.Confine

  @moduletag :tmp_dir

  defp binds(argv), do: for(["--bind", src, _] <- Enum.chunk_every(argv, 3, 1, :discard), do: src)
  defp ro_binds(argv), do: for(["--ro-bind", src, _] <- Enum.chunk_every(argv, 3, 1, :discard), do: src)

  test "listed empty dirs are bound through their parent, siblings stay read-only", ctx do
    parent = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "tree"))
    a = Path.join(parent, "a")
    b = Path.join(parent, "b")
    c = Path.join(parent, "c")
    Enum.each([a, b, c], &File.mkdir_p!/1)

    argv =
      Confine.bwrap_argv(%{"class" => "data_delete", "cwd" => parent, "paths" => [a, b], "argv" => ["rm", "-d", a, b]})

    assert parent in binds(argv)
    refute a in binds(argv)
    refute b in binds(argv)
    assert c in ro_binds(argv)
  end

  test "a data_delete with the parent as cwd binds it once", ctx do
    parent = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "tree2"))
    a = Path.join(parent, "a")
    File.mkdir_p!(a)

    argv = Confine.bwrap_argv(%{"class" => "data_delete", "cwd" => parent, "paths" => [a], "argv" => ["rm", "-d", a]})

    assert binds(argv) == [parent]
  end
end
