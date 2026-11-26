defmodule Polianka.Persist.RawTest do
  @moduledoc "Persist.Raw: the class-tagged writers for files that are not state (logs, exports, markers, blobs)."
  use ExUnit.Case, async: true
  alias Polianka.Persist.Raw

  @moduletag :tmp_dir

  test "write, append, rename, copy and write_atomic keep the bytes", %{tmp_dir: d} do
    File.mkdir_p!(Path.join(d, "x"))
    a = Path.join(d, "x/a.log")
    assert :ok = Raw.write(:log, a, "one\n")
    assert :ok = Raw.append(:log, a, "two\n")
    assert File.read!(a) == "one\ntwo\n"
    b = Path.join(d, "b.log")
    assert :ok = Raw.rename(:log, a, b)
    refute File.exists?(a)
    c = Path.join(d, "c.log")
    assert :ok = Raw.copy(:log, b, c)
    assert File.read!(c) == "one\ntwo\n"
    assert :ok = Raw.write_atomic(:export, Path.join(d, "e/out.json"), ~s({"a":1}))
    assert File.read!(Path.join(d, "e/out.json")) == ~s({"a":1})
  end

  test "an unknown class is refused" do
    [bad, worse] = Enum.shuffle([:state, :nope])
    assert_raise FunctionClauseError, fn -> Raw.write(bad, "/tmp/never", "x") end
    assert_raise FunctionClauseError, fn -> Raw.append(worse, "/tmp/never", "x") end
  end

  test "state is not a class: every class is a non-state file" do
    refute :state in Raw.classes()
    assert :log in Raw.classes()
  end
end
