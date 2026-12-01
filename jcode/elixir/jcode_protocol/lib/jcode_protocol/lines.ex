defmodule JcodeProtocol.Lines do
  @moduledoc """
  NDJSON receive buffer. Feed it bytes as they arrive; it returns the complete frames and keeps the rest.

      buf = JcodeProtocol.Lines.new()
      {:ok, frames, buf} = JcodeProtocol.Lines.feed(buf, data)

  A line (newline excluded) longer than `JcodeProtocol.max_frame_bytes/0`, or a partial line that already
  exceeds it, is `{:error, :frame_too_large}`; the connection should be dropped then. Empty lines are skipped.
  """

  defstruct rest: "", max: 1_048_576

  @type t :: %__MODULE__{rest: binary(), max: pos_integer()}

  @doc "A new empty buffer. `max` (bytes per frame) defaults to 1 MiB."
  def new(max \\ JcodeProtocol.max_frame_bytes()), do: %__MODULE__{max: max}

  @doc "Appends `data` and returns the complete lines (without newline) and the buffer holding the rest."
  @spec split(t(), binary()) :: {:ok, [binary()], t()} | {:error, :frame_too_large}
  def split(%__MODULE__{rest: rest, max: max} = buf, data) when is_binary(data) do
    [tail | lines] = (rest <> data) |> :binary.split("\n", [:global]) |> Enum.reverse()
    lines = lines |> Enum.reverse() |> Enum.map(&String.trim_trailing(&1, "\r")) |> Enum.reject(&(&1 == ""))

    if byte_size(tail) > max or Enum.any?(lines, &(byte_size(&1) > max)),
      do: {:error, :frame_too_large},
      else: {:ok, lines, %{buf | rest: tail}}
  end

  @doc "Like `split/2` but decodes each line with `JcodeProtocol.Frame.decode/1`; stops at the first bad line."
  @spec feed(t(), binary()) :: {:ok, [JcodeProtocol.Frame.t()], t()} | {:error, term()}
  def feed(buf, data) do
    with {:ok, lines, buf} <- split(buf, data),
         {:ok, frames} <- decode_all(lines, []) do
      {:ok, frames, buf}
    end
  end

  defp decode_all([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_all([line | lines], acc) do
    case JcodeProtocol.Frame.decode(line) do
      {:ok, frame} -> decode_all(lines, [frame | acc])
      {:error, reason} -> {:error, {:bad_line, reason}}
    end
  end
end
