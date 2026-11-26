defmodule Polianka.Root.PromptLibraryTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog
  alias Polianka.Root.PromptCompose

  @fx Path.join(__DIR__, "fixtures")

  setup do
    dir = Path.join(System.tmp_dir!(), "promptlib-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.cp_r!(Path.join(@fx, "prompts"), Path.join(dir, "shipped"))
    File.cp_r!(Path.join(@fx, "folder_repo"), Path.join(dir, "repo"))

    on_exit(fn ->
      File.chmod(Path.join(dir, "repo/dev/prompts/manager.md"), 0o644)
      File.rm_rf(dir)
    end)

    %{dir: dir, opts: [shipped_dir: Path.join(dir, "shipped"), repo: Path.join(dir, "repo")]}
  end

  test "an unreadable dev/prompts file is skipped with a warning", %{dir: dir, opts: opts} do
    f = Path.join(dir, "repo/dev/prompts/manager.md")
    File.chmod!(f, 0o000)
    if match?({:ok, _}, File.read(f)), do: flunk("running as a user that ignores file modes")

    {lib, log} = with_log(fn -> PromptCompose.load_library(opts) end)
    assert log =~ "unreadable"
    refute Map.has_key?(lib.folder, "manager")
    assert Map.has_key?(lib.folder, "base")
    assert Enum.any?(lib.warnings, &(&1 =~ "dev/prompts/manager.md skipped: unreadable"))
  end

  test "an unchanged library does not rewrite persistent_term", %{opts: opts} do
    key = {PromptCompose, :lib, opts[:shipped_dir], opts[:repo]}
    opts = opts ++ [sig_ms: 0]
    lib = PromptCompose.cached_library(opts)
    before = :persistent_term.get(key)
    Process.sleep(5)
    assert PromptCompose.cached_library(opts) == lib
    assert :erts_debug.same(:persistent_term.get(key), before)

    # a changed file still reloads
    File.write!(
      Path.join(opts[:repo], "dev/prompts/extra.md"),
      File.read!(Path.join(opts[:repo], "dev/prompts/base.md"))
    )

    PromptCompose.cached_library(opts)
    refute :erts_debug.same(:persistent_term.get(key), before)
    :persistent_term.erase(key)
  end
end
