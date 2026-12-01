defmodule Polianka.Tools.Worktree.LineSink do
  @moduledoc """
  A Collectable for MuonTrap's `:into`: it keeps the whole output (the check's log and result) and calls `on_line`
  for each complete line as the output arrives. MuonTrap feeds it in the calling process, so the callback runs there
  too: no extra process and no polling. `on_line` gets each line without its newline.
  """

  defstruct on_line: nil, buf: "", out: []

  @doc "A sink that calls `on_line` (a 1-arity fun, or nil) for each line of the output."
  def new(on_line), do: %__MODULE__{on_line: on_line}

  @doc false
  def feed(%__MODULE__{} = sink, data) do
    {complete, [rest]} = (sink.buf <> data) |> String.split("\n") |> Enum.split(-1)
    Enum.each(complete, &emit(sink, &1))
    %{sink | buf: rest, out: [sink.out, data]}
  end

  @doc false
  def finish(%__MODULE__{} = sink) do
    if sink.buf != "", do: emit(sink, sink.buf)
    IO.iodata_to_binary(sink.out)
  end

  defp emit(%__MODULE__{on_line: nil}, _line), do: :ok
  defp emit(%__MODULE__{on_line: on_line}, line), do: on_line.(String.trim_trailing(line, "\r"))
end

defimpl Collectable, for: Polianka.Tools.Worktree.LineSink do
  alias Polianka.Tools.Worktree.LineSink

  def into(sink) do
    fun = fn
      acc, {:cont, data} -> LineSink.feed(acc, data)
      acc, :done -> LineSink.finish(acc)
      _acc, :halt -> :ok
    end

    {sink, fun}
  end
end
