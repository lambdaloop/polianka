defmodule Polianka.PortCmdTest do
  use ExUnit.Case, async: true

  alias Polianka.PortCmd

  test "returns the output and the exit status" do
    assert {"abc", 3} = PortCmd.cmd("sh", ["-c", "printf abc; exit 3"], timeout: 5_000)
  end

  test "a command that exits at once after many chunks never takes the caller down" do
    for _ <- 1..50 do
      assert {out, 0} = PortCmd.cmd("sh", ["-c", "head -c 300000 /dev/zero"], timeout: 5_000)
      assert byte_size(out) == 300_000
    end
  end

  test "a command past its timeout returns :timeout" do
    assert {"", :timeout} = PortCmd.cmd("sleep", ["5"], timeout: 200)
  end

  test "a command that is not on PATH raises an error that names it" do
    assert_raise ErlangError, ~r/definitely-not-a-command-polianka/, fn ->
      PortCmd.cmd("definitely-not-a-command-polianka", [], timeout: 1_000)
    end
  end
end
