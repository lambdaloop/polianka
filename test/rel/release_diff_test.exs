defmodule Polianka.Rel.ReleaseDiffTest do
  use ExUnit.Case, async: true

  # pe_changed_mods (scripts/release-diff.sh) decides which modules hot-reload.sh loads. Elixir's type
  # checker chunk (ExCk) of a module changes when a module it calls changes, so a byte compare listed
  # ~40 untouched modules (supervisors among them) and every deploy restarted the hub. Only code
  # (beam_lib:md5) or attribute (@vsn) differences count.

  @lib Path.expand("../../scripts/release-diff.sh", __DIR__)

  @moduletag :tmp_dir

  # compiled and unloaded again, so the same module name can be built twice without a redefine warning
  defp beam(src) do
    [{mod, bin}] = Code.compile_string(src)
    :code.purge(mod)
    :code.delete(mod)
    bin
  end

  defp with_chunk(bin, chunk) do
    {:ok, _, chunks} = :beam_lib.all_chunks(bin)
    {:ok, out} = :beam_lib.build_module(chunks ++ [chunk])
    out
  end

  defp rel(dir, beams) do
    ebin = Path.join(dir, "lib/polianka-0.1/ebin")
    File.mkdir_p!(ebin)
    for {m, bin} <- beams, do: File.write!(Path.join(ebin, m <> ".beam"), bin)
    dir
  end

  defp changed(old, new) do
    {out, 0} = System.cmd("bash", ["-c", "source #{@lib}; pe_changed_mods #{old} #{new}"], env: [])
    out |> String.split("\n", trim: true) |> Enum.sort()
  end

  test "lists real code and @vsn changes and new modules, not chunk-only differences", %{tmp_dir: tmp} do
    a = beam("defmodule RDiff.A do\n def f, do: 1\nend")
    v1 = beam("defmodule RDiff.V do\n @vsn 1\n def f, do: 1\nend")
    v2 = beam("defmodule RDiff.V do\n @vsn 2\n def f, do: 1\nend")
    a2 = beam("defmodule RDiff.A do\n def f, do: 2\nend")

    old = rel(Path.join(tmp, "old"), [{"Same", a}, {"Chunk", a}, {"Code", a}, {"Vsn", v1}, {"Fake", "beam1"}])

    new =
      rel(Path.join(tmp, "new"), [
        {"Same", a},
        {"Chunk", with_chunk(a, {~c"ExXX", "other type info"})},
        {"Code", a2},
        {"Vsn", v2},
        {"Fake", "beam2"},
        {"Added", a}
      ])

    assert changed(old, new) == ~w(Added Code Fake Vsn)
  end
end
