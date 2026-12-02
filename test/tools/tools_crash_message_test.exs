defmodule Polianka.ToolsCrashMessageTest do
  use ExUnit.Case, async: true

  test "an unexpected exception names the Polianka function that raised it" do
    stack =
      try do
        :erlang.binary_to_atom(1, :utf8)
      rescue
        _ -> __STACKTRACE__
      end

    msg = Polianka.Tools.crash_message(%ArgumentError{message: "argument error"}, stack)
    assert msg =~ "argument error (in Polianka.ToolsCrashMessageTest."
    assert msg =~ ~r/\/\d+:\d+\)$/
  end

  test "a plain raise keeps its own message" do
    assert Polianka.Tools.crash_message(%RuntimeError{message: "boom"}, [{Polianka.Tools, :call, 3, [line: 9]}]) ==
             "boom"
  end

  test "a stack without a Polianka frame leaves the message alone" do
    assert Polianka.Tools.crash_message(%ArgumentError{message: "bad"}, [{Enum, :map, 2, []}]) == "bad"
  end
end
