defmodule Polianka.Config.Toml do
  @moduledoc """
  The small TOML subset the config files use: `key = value` lines, `[table]` headers (ignored, keys are flat),
  `#` comments, integers (with `_`), floats, booleans, basic and literal strings, and one-line arrays and inline
  tables (`{ key = value, "quoted key" = value }`, read as a map with string keys) of those, nested freely.
  Anything else is a parse error naming the line.
  """

  @escapes %{"b" => "\b", "t" => "\t", "n" => "\n", "f" => "\f", "r" => "\r", "\"" => "\"", "\\" => "\\"}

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
  `value` is an integer, boolean, string, or a list or map of those.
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

  @doc "TOML text of a scalar, or of a one-line array or inline table of values."
  @spec encode_value(term) :: String.t()
  def encode_value(v) when is_integer(v) or is_boolean(v), do: to_string(v)
  def encode_value(v) when is_float(v), do: Float.to_string(v)
  def encode_value(v) when is_binary(v), do: JSON.encode!(v)
  def encode_value(v) when is_list(v), do: "[" <> Enum.map_join(v, ", ", &encode_value/1) <> "]"
  def encode_value(v) when v == %{}, do: "{}"

  def encode_value(v) when is_map(v) do
    "{ " <>
      Enum.map_join(Enum.sort(v), ", ", fn {k, x} -> encode_key(to_string(k)) <> " = " <> encode_value(x) end) <> " }"
  end

  defp encode_key(k), do: if(Regex.match?(~r/^[A-Za-z0-9_-]+$/, k), do: k, else: JSON.encode!(k))

  defp strip_comment(line) do
    {out, _} =
      line
      |> String.graphemes()
      |> Enum.reduce_while({[], nil}, fn
        "#", {acc, nil} -> {:halt, {acc, nil}}
        c, {acc, q} -> {:cont, {[c | acc], quote_state(q, c)}}
      end)

    out |> Enum.reverse() |> Enum.join() |> String.trim()
  end

  # nil outside a string, "\"" or "'" inside one, :esc right after a backslash in a basic string
  defp quote_state(:esc, _), do: "\""
  defp quote_state("\"", "\\"), do: :esc
  defp quote_state(nil, c) when c in ["\"", "'"], do: c
  defp quote_state(c, c), do: nil
  defp quote_state(q, _), do: q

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
  defp value("\"" <> _ = s), do: quoted(s, ~r/^"((?:[^"\\]|\\.)*)"$/, &unescape/1)
  defp value("'" <> _ = s), do: quoted(s, ~r/^'([^']*)'$/, & &1)
  defp value("[" <> _ = s), do: array(s)
  defp value("{" <> _ = s), do: table(s)

  defp value(s) do
    t = String.replace(s, "_", "")

    case {Integer.parse(t), Float.parse(t)} do
      {{i, ""}, _} -> {:ok, i}
      {_, {f, ""}} -> {:ok, f}
      _ -> {:error, "bad value #{inspect(s)}"}
    end
  end

  defp quoted(s, re, decode) do
    case Regex.run(re, s) do
      [_, body] -> {:ok, decode.(body)}
      _ -> {:error, "bad string #{inspect(s)}"}
    end
  end

  # the TOML basic-string escapes: \b \t \n \f \r \" \\ \uXXXX \UXXXXXXXX; anything else stays as written
  defp unescape(body) do
    Regex.replace(~r/\\(?:u([0-9A-Fa-f]{4})|U([0-9A-Fa-f]{8})|(.))/su, body, fn whole, u4, u8, c ->
      cond do
        u4 != "" -> codepoint(u4, whole)
        u8 != "" -> codepoint(u8, whole)
        true -> Map.get(@escapes, c, whole)
      end
    end)
  end

  defp codepoint(hex, whole) do
    case hex |> String.to_integer(16) |> then(&:unicode.characters_to_binary([&1])) do
      s when is_binary(s) -> s
      _ -> whole
    end
  rescue
    _ in [ArgumentError] -> whole
  end

  defp array(s) do
    with true <- String.ends_with?(s, "]") || {:error, "unterminated array"} do
      inner = s |> String.slice(1..-2//1) |> String.trim()
      items(split_items(inner))
    end
  end

  defp table(s) do
    with true <- String.ends_with?(s, "}") || {:error, "unterminated inline table"} do
      s
      |> String.slice(1..-2//1)
      |> split_items()
      |> Enum.reduce_while({:ok, %{}}, fn item, {:ok, acc} ->
        case pair(String.trim(item)) do
          {:ok, k, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
          err -> {:halt, err}
        end
      end)
    end
  end

  defp pair(item) do
    case Regex.run(~r/^(?:"((?:[^"\\]|\\.)*)"|([A-Za-z0-9_-]+))\s*=\s*(.*)$/s, item) do
      [_, quoted, bare, v] ->
        key = if quoted != "", do: unescape(quoted), else: bare
        with {:ok, val} <- value(String.trim(v)), do: {:ok, key, val}

      _ ->
        {:error, "bad inline table entry #{inspect(item)}"}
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

  # split on commas outside quotes and outside nested arrays and inline tables
  defp split_items(inner) do
    {items, cur, _, _} =
      inner
      |> String.graphemes()
      |> Enum.reduce({[], [], nil, 0}, &split_step/2)

    [join_rev(cur) | items] |> Enum.reverse() |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp split_step(",", {items, cur, nil, 0}), do: {[join_rev(cur) | items], [], nil, 0}
  defp split_step(c, {items, cur, nil, d}) when c in ["[", "{"], do: {items, [c | cur], nil, d + 1}
  defp split_step(c, {items, cur, nil, d}) when c in ["]", "}"], do: {items, [c | cur], nil, d - 1}
  defp split_step(c, {items, cur, q, d}), do: {items, [c | cur], quote_state(q, c), d}

  defp join_rev(chars), do: chars |> Enum.reverse() |> Enum.join()
end
