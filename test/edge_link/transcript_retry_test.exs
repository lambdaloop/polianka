defmodule Polianka.EdgeLink.TranscriptRetryTest do
  @moduledoc "A transcript write that fails on a store timeout is retried, not dropped on the first failure."
  use ExUnit.Case, async: true
  alias Polianka.EdgeLink.Native

  # each call pops the next result from the test process dictionary
  defp sequence(results) do
    Process.put(:transcript_put_results, results)

    fn ->
      [next | rest] = Process.get(:transcript_put_results)
      Process.put(:transcript_put_results, rest)
      next
    end
  end

  defp left, do: Process.get(:transcript_put_results)

  test "a write that times out twice and then lands is stored and not dropped" do
    put = sequence([{:error, :timeout}, {:error, :timeout}, :ok])

    assert Native.retry_put(put, 3, 0) == :ok
    assert left() == []
  end

  test "after the attempts run out the last error is returned, so the loss can be counted" do
    put = sequence([{:error, :timeout}, {:error, :timeout}, {:error, :timeout}])

    assert Native.retry_put(put, 3, 0) == {:error, :timeout}
    assert left() == []
  end

  test "a successful write is not retried" do
    put = sequence([{:ok, 1}, :never_called])

    assert Native.retry_put(put, 3, 0) == :ok
    assert left() == [:never_called]
  end

  test "a bare failure value is reported as an error" do
    put = sequence([:bad])

    assert Native.retry_put(put, 1, 0) == {:error, :bad}
  end
end
