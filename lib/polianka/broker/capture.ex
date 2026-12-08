defmodule Polianka.Broker.Capture do
  @moduledoc """
  Keeps the tail of a run's output for its result message. Chunks collect in the run's process
  dictionary: `start/0` resets them, `keep/1` is the runner's output sink, and `output/2` returns the
  last ~256 KB with a note when the run timed out or the runner failed.
  """

  @cap 256 * 1024

  def start, do: Process.put(:broker_out, {0, []})

  def keep(chunk) do
    {n, acc} = Process.get(:broker_out)
    acc = [chunk | acc]
    n = n + byte_size(chunk)
    # keep the last ~256 KB
    {n, acc} =
      if n > 2 * @cap,
        do:
          (
            b = tail(acc, @cap)
            {byte_size(b), [b]}
          ),
        else: {n, acc}

    Process.put(:broker_out, {n, acc})
  end

  def output(r, timeout) do
    {_, acc} = Process.get(:broker_out)
    out = tail(acc, @cap)

    cond do
      r[:timed_out] -> out <> "\n[broker: timed out after #{div(timeout, 1000)}s, process group killed]"
      r[:error] -> out <> "\n[broker: #{r.error}]"
      true -> out
    end
  end

  defp tail(acc, cap) do
    b = acc |> Enum.reverse() |> IO.iodata_to_binary()
    if byte_size(b) > cap, do: binary_part(b, byte_size(b) - cap, cap), else: b
  end
end
