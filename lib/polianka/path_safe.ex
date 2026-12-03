defmodule Polianka.PathSafe do
  @moduledoc """
  Lexical path checks shared by access gates: normalization without touching the
  filesystem, component-wise containment, and session-name validation.
  """

  @name_max 64

  @doc """
  Lexically normalize `path` (absolute, or relative to `base`). Resolves "." and
  "..". Returns `{:ok, abs}` or `:error` when the path contains NUL, or when a
  relative path climbs above `base` (`..` escaping the base is unresolvable).
  """
  def normalize(path, base \\ nil)

  def normalize(path, base) when is_binary(path) do
    cond do
      String.contains?(path, <<0>>) ->
        :error

      String.starts_with?(path, "/") ->
        {:ok, collapse(path)}

      is_binary(base) and String.starts_with?(base, "/") ->
        b = collapse(base)
        p = collapse(Path.join(b, path))
        if under?(p, b), do: {:ok, p}, else: :error

      true ->
        :error
    end
  end

  def normalize(_, _), do: :error

  defp collapse(path) do
    segs =
      path
      |> String.split("/", trim: true)
      |> Enum.reduce([], fn
        ".", acc -> acc
        "..", [] -> []
        "..", [_ | t] -> t
        s, acc -> [s | acc]
      end)

    "/" <> (segs |> Enum.reverse() |> Enum.join("/"))
  end

  @doc "True when `p` equals `root` or lies below it, compared on path components."
  def under?(p, root) when is_binary(p) and is_binary(root) do
    r = String.trim_trailing(root, "/")
    r == "" or p == r or String.starts_with?(p, r <> "/")
  end

  def under?(_, _), do: false

  @doc "True when a relative path/glob has a `..`, `.` component misuse or NUL."
  def dotdot?(p) when is_binary(p),
    do: String.contains?(p, <<0>>) or Enum.any?(String.split(p, "/"), &(&1 == ".."))

  def dotdot?(_), do: false

  @doc "A session name usable as a path component: no /, \\, .., NUL, leading dot; 1..64 bytes."
  def valid_name?(n) when is_binary(n) do
    n != "" and byte_size(n) <= @name_max and not String.starts_with?(n, ".") and
      not String.contains?(n, ["/", "\\", <<0>>, ".."]) and String.printable?(n)
  end

  def valid_name?(_), do: false

  @doc "Realpath (follows every symlink component). `{:ok, real}` or `:error` for missing paths."
  def realpath(path) when is_binary(path) do
    case normalize(path) do
      {:ok, p} -> resolve(String.split(p, "/", trim: true), "/", 0)
      :error -> :error
    end
  end

  @doc "Realpath of the deepest existing ancestor plus the missing tail (lexical). `:error` on NUL/loops."
  def realpath_loose(path) when is_binary(path) do
    case normalize(path) do
      {:ok, p} -> resolve(String.split(p, "/", trim: true), "/", 0, true)
      :error -> :error
    end
  end

  defp resolve(segs, acc, n), do: resolve(segs, acc, n, false)
  defp resolve(_, _, n, _) when n > 40, do: :error
  defp resolve([], acc, _, _), do: {:ok, acc}

  defp resolve([s | rest], acc, n, loose) do
    next = Path.join(acc, s)

    case Polianka.Fs.read_link(next) do
      {:ok, target} ->
        t = if String.starts_with?(target, "/"), do: target, else: Path.join(acc, target)
        {:ok, t} = normalize(t)
        resolve(String.split(t, "/", trim: true) ++ rest, "/", n + 1, loose)

      {:error, :einval} ->
        resolve(rest, next, n, loose)

      {:error, _} ->
        cond do
          Polianka.Fs.exists?(next) -> resolve(rest, next, n, loose)
          loose -> {:ok, Path.join([next | rest])}
          true -> :error
        end
    end
  end
end
