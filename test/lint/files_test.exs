defmodule Polianka.Lint.FilesTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Polianka.Lint.Files

  test "reads every file, in the order given", %{tmp_dir: dir} do
    paths = for i <- 1..50, do: Path.join(dir, "f#{i}.ex")
    for {p, i} <- Enum.with_index(paths), do: File.write!(p, "file #{i}")

    assert Files.read!(paths) == for({p, i} <- Enum.with_index(paths), do: {p, "file #{i}"})
  end

  test "a missing file raises like File.read!", %{tmp_dir: dir} do
    assert_raise File.Error, ~r/no such file/, fn -> Files.read!([Path.join(dir, "gone.ex")]) end
  end
end
