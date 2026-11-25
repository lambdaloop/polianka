defmodule Polianka.TestWait do
  @moduledoc """
  Condition polls for tests: wait until a fact holds instead of sleeping a fixed time.

  `until/3` returns `:ok` as soon as `fun` returns a truthy value and fails the test
  at the deadline. Use it for positive effects that happen on another process
  (a message stored, a child process gone); keep a plain `Process.sleep` only when
  the test asserts that something did NOT happen.
  """
  import ExUnit.Assertions

  def until(fun, timeout_ms \\ 5_000, interval_ms \\ 10) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    poll(fun, deadline, interval_ms)
  end

  defp poll(fun, deadline, interval_ms) do
    cond do
      fun.() -> :ok
      System.monotonic_time(:millisecond) >= deadline -> flunk("condition not met before the deadline")
      true -> Process.sleep(interval_ms) && poll(fun, deadline, interval_ms)
    end
  end
end
