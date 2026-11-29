defmodule Polianka.PjcodePickTest do
  use ExUnit.Case, async: true

  @script Path.expand("../bin/pjcode-pick", __DIR__)

  @py """
  import importlib.machinery, importlib.util, os, sys
  ld = importlib.machinery.SourceFileLoader("pick", sys.argv[1])
  m = importlib.util.module_from_spec(importlib.util.spec_from_loader("pick", ld))
  ld.exec_module(m)
  r, w = os.pipe()
  os.write(w, bytes.fromhex(sys.argv[2]))
  print(m.read_key(r))
  """

  defp key(hex) do
    case System.find_executable("python3") do
      nil ->
        :skip

      py ->
        py
        |> System.cmd(["-c", @py, @script, hex], stderr_to_stdout: true, env: [{"RELEASE_COOKIE", nil}])
        |> elem(0)
        |> String.trim()
    end
  end

  test "a non-ASCII character is one char key and a stray continuation byte is ignored" do
    if key("41") != :skip do
      assert key("c3a9") == "char:é"
      assert key("f09f9880") == "char:😀"
      assert key("80") == "ignore"
      assert key("0a") == "enter"
    end
  end
end
