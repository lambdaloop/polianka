defmodule Polianka.Edge.RuntimeConfigCacheTest do
  use ExUnit.Case, async: false
  alias Polianka.Edge.Runtime

  @moduletag :tmp_dir

  setup do
    Application.put_env(:polianka, :config_ttl_ms, 0)
    on_exit(fn -> Application.delete_env(:polianka, :config_ttl_ms) end)
  end

  test "an edited config.toml is read again, an untouched one is served from the cache", %{tmp_dir: dir} do
    path = Path.join(dir, "config.toml")
    File.write!(path, "[provider]\ndefault_model = \"a\"\n")
    File.touch!(path, 1_700_000_000)
    assert {:ok, one} = Runtime.read_config(path)
    assert one =~ "\"a\""

    # same mtime: the stat says unchanged, the cached text is kept even though the bytes differ
    File.write!(path, "[provider]\ndefault_model = \"b\"\n")
    File.touch!(path, 1_700_000_000)
    assert {:ok, ^one} = Runtime.read_config(path)

    File.touch!(path, 1_700_000_100)
    assert {:ok, two} = Runtime.read_config(path)
    assert two =~ "\"b\""
  end

  test "a missing file is an error, not a crash", %{tmp_dir: dir} do
    assert {:error, :enoent} = Runtime.read_config(Path.join(dir, "none.toml"))
  end
end
