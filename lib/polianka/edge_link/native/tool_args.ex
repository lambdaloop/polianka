defmodule Polianka.EdgeLink.Native.ToolArgs do
  @moduledoc """
  Size caps for tool-call arguments in transcript entries (TS transcript.ts toolCallInfo/capArgs):
  write/edit args keep 256 kB, other tools 16 kB per string and 50 array items; `args_cut` maps
  the dotted path of each cut value to its line / item count.
  """

  @arg_str_max 16 * 1024
  @write_str_max 256 * 1024
  @arg_array_max 50
  @doc "Per-string cap (bytes) for write/edit arguments and edit diffs."
  def write_str_max, do: @write_str_max

  @doc "The capped `args` (and `args_cut` when something was cut) of a tool call."
  def tool_args(_name, nil), do: %{}

  def tool_args(name, args) do
    max = if name in ["write", "edit"], do: @write_str_max, else: @arg_str_max
    {v, cut} = cap_args(args, 0, max, %{}, "")
    if cut == %{}, do: %{"args" => v}, else: %{"args" => v, "args_cut" => cut}
  end

  defp cap_args(v, _d, max, cut, path) when is_binary(v) do
    if byte_size(v) <= max, do: {v, cut}, else: {cap(v, max), Map.put(cut, path, length(String.split(v, "\n")))}
  end

  defp cap_args(v, d, _max, cut, _path) when (is_map(v) or is_list(v)) and d > 6, do: {"…", cut}

  defp cap_args(v, d, max, cut, path) when is_list(v) do
    {out, cut} =
      v
      |> Enum.take(@arg_array_max)
      |> Enum.with_index()
      |> Enum.map_reduce(cut, fn {x, i}, c -> cap_args(x, d + 1, max, c, at(path, i)) end)

    if length(v) > @arg_array_max,
      do: {out ++ ["… #{length(v) - @arg_array_max} more"], Map.put(cut, path, length(v))},
      else: {out, cut}
  end

  defp cap_args(v, d, max, cut, path) when is_map(v) do
    {kv, cut} =
      Enum.map_reduce(v, cut, fn {k, x}, c ->
        {y, c} = cap_args(x, d + 1, max, c, at(path, k))
        {{k, y}, c}
      end)

    {Map.new(kv), cut}
  end

  defp cap_args(v, _d, _max, cut, _path), do: {v, cut}

  defp at("", k), do: to_string(k)
  defp at(p, k), do: "#{p}.#{k}"

  def cap(s, max) do
    valid_prefix(binary_part(s, 0, max)) <> "…"
  end

  defp valid_prefix(b) do
    if String.valid?(b) or b == "", do: b, else: valid_prefix(binary_part(b, 0, byte_size(b) - 1))
  end
end
