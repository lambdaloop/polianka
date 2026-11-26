defmodule Polianka.Config.Toml do
  @moduledoc """
  The small TOML subset the config files use: `key = value` lines, `[table]` headers (ignored, keys are flat),
  `#` comments, integers (with `_`), floats, booleans, basic and literal strings, and one-line arrays of those.
  Anything else is a parse error naming the line.
  """

  @doc "Parse `text` into `{:ok, %{String.t() => term}}` or `{:error, \"line N: ...\"}`."
  @spec parse(String.t()) :: {:ok, map} | {:error, String.t()}
  def parse(text) do
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, %{}}, fn {line, n}, {:ok, acc} ->
      case parse_line(strip_comment(line)) do
        :skip -> {:cont, {:ok, acc}}
        {:ok, k, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
        {:error, msg} -> {:halt, {:error, "line #{n}: #{msg}"}}
      end
    end)
  end

  @doc """
  `text` with `key` set to `value` (replacing its line, or appended). Comments and other lines stay as they are.
  `value` is an integer, boolean, string or a list of those.
  """
  @spec put(String.t(), String.t(), term) :: String.t()
  def put(text, key, value) do
    line = "#{key} = #{encode_value(value)}"
    lines = String.split(text, "\n")

    if Enum.any?(lines, &key_line?(&1, key)) do
      Enum.map_join(lines, "\n", fn l -> if key_line?(l, key), do: line, else: l end)
    else
      String.trim_trailing(text, "\n")
      |> Kernel.<>(if(String.trim(text) == "", do: "", else: "\n"))
      |> Kernel.<>(line <> "\n")
    end
  end

  @doc "`text` without the line of `key`."
  @spec delete(String.t(), String.t()) :: String.t()
  def delete(text, key), do: text |> String.split("\n") |> Enum.reject(&key_line?(&1, key)) |> Enum.join("\n")

  defp key_line?(line, key), do: Regex.match?(~r/^\s*#{Regex.escape(key)}\s*=/, line)

  @doc "TOML text of a scalar or a one-line array of scalars."
  @spec encode_value(term) :: String.t()
  def encode_value(v) when is_integer(v) or is_boolean(v), do: to_string(v)
  def encode_value(v) when is_float(v), do: Float.to_string(v)
  def encode_value(v) when is_binary(v), do: JSON.encode!(v)
  def encode_value(v) when is_list(v), do: "[" <> Enum.map_join(v, ", ", &encode_value/1) <> "]"

  defp strip_comment(line) do
    {out, _} =
      line
      |> String.graphemes()
      |> Enum.reduce_while({[], nil}, fn
        "#", {acc, nil} -> {:halt, {acc, nil}}
        c, {acc, q} when c in ["\"", "'"] -> {:cont, {[c | acc], toggle(q, c)}}
        c, {acc, q} -> {:cont, {[c | acc], q}}
      end)

    out |> Enum.reverse() |> Enum.join() |> String.trim()
  end

  defp toggle(nil, c), do: c
  defp toggle(c, c), do: nil
  defp toggle(q, _), do: q

  defp parse_line(""), do: :skip
  defp parse_line("[" <> _), do: :skip

  defp parse_line(line) do
    case String.split(line, "=", parts: 2) do
      [k, v] ->
        k = String.trim(k)

        with true <- Regex.match?(~r/^[A-Za-z0-9_.-]+$/, k) || {:error, "bad key #{inspect(k)}"},
             {:ok, val} <- value(String.trim(v)) do
          {:ok, k |> String.split(".") |> List.last(), val}
        end

      _ ->
        {:error, "expected key = value"}
    end
  end

  defp value("true"), do: {:ok, true}
  defp value("false"), do: {:ok, false}
  defp value("\"" <> _ = s), do: quoted(s, ~r/^"((?:[^"\\]|\\.)*)"$/)
  defp value("'" <> _ = s), do: quoted(s, ~r/^'([^']*)'$/)
  defp value("[" <> _ = s), do: array(s)

  defp value(s) do
    t = String.replace(s, "_", "")

    case {Integer.parse(t), Float.parse(t)} do
      {{i, ""}, _} -> {:ok, i}
      {_, {f, ""}} -> {:ok, f}
      _ -> {:error, "bad value #{inspect(s)}"}
    end
  end

  defp quoted(s, re) do
    case Regex.run(re, s) do
      [_, body] -> {:ok, body |> String.replace("\\\"", "\"") |> String.replace("\\\\", "\\")}
      _ -> {:error, "bad string #{inspect(s)}"}
    end
  end

  defp array(s) do
    with true <- String.ends_with?(s, "]") || {:error, "unterminated array"} do
      inner = s |> String.slice(1..-2//1) |> String.trim()
      items(split_items(inner))
    end
  end

  defp items(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case value(String.trim(item)) do
        {:ok, v} -> {:cont, {:ok, [v | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, Enum.reverse(l)}
      err -> err
    end
  end

  # split on commas outside quotes
  defp split_items(inner) do
    {items, cur, _} =
      inner
      |> String.graphemes()
      |> Enum.reduce({[], [], nil}, fn
        ",", {items, cur, nil} -> {[cur |> Enum.reverse() |> Enum.join() | items], [], nil}
        c, {items, cur, q} when c in ["\"", "'"] -> {items, [c | cur], toggle(q, c)}
        c, {items, cur, q} -> {items, [c | cur], q}
      end)

    [cur |> Enum.reverse() |> Enum.join() | items] |> Enum.reverse() |> Enum.reject(&(String.trim(&1) == ""))
  end
end
