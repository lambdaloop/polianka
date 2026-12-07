defmodule Polianka.Watches.Scan do
  @moduledoc """
  Failure-marker scan of a job's output files (c11 NoFalseDone). The BEAM reads each output only inside the owning
  session's folders (`Core.contained/3`), never through a hub-side shell, so a sandboxed session cannot widen what
  the hub reads. The whole output is scanned once, incrementally by byte offset (the state rides on the watch row
  as `scan`), so a large log is not read again on every check.

  `lines/4` renders one line per output for the check result, which the job kind's fail regex reads:

      output <path>: markers=<n>[ first="<line>"]
      output <path>: markers=scanning (<bytes> bytes read)
      output <path>: markers=missing
      output <path>: markers=refused (<why>)
  """

  alias Polianka.Watches.Core

  @chunk 8_388_608
  # bytes read per check and output; a larger output is finished over the next checks (verdict waits meanwhile)
  @budget 268_435_456

  @default_markers [
    "Traceback \\(most recent call last\\)",
    "^[A-Za-z_.]*(Error|Exception): ",
    "CUDA out of memory",
    "\\bloss[ =:]+nan\\b",
    "^Killed$",
    "Segmentation fault",
    "Exited with exit code",
    "TERM_MEMLIMIT"
  ]

  @doc "The default failure markers (EREs, one per line kind)."
  def default_markers, do: @default_markers

  @doc "The combined marker regex for `markers` (a list of regexes; nil or [] -> the defaults)."
  def marker_regex(markers) do
    ms = if markers in [nil, []], do: @default_markers, else: List.wrap(markers)
    Regex.compile!("(?:" <> Enum.join(ms, ")|(?:") <> ")", "m")
  end

  @doc """
  Scan one file incrementally from its saved state (`%{"offset", "count", "first"}` or nil): reads at most
  `@budget` new bytes, up to the last complete line, and adds their marker hits. A file that shrank (rewritten)
  is scanned again from the start. Returns `{:ok, state, finished?}` or `{:error, :missing | why}`.
  """
  def scan(path, roots, cwd, rx, prev \\ nil) do
    case Core.contained(path, roots, cwd) do
      {:ok, real} -> scan_real(real, rx, prev)
      {:error, "missing"} -> {:error, :missing}
      {:error, why} -> {:error, why}
    end
  end

  defp scan_real(real, rx, prev) do
    with {:ok, %{size: size}} <- File.stat(real),
         {:ok, io} <- File.open(real, [:read, :binary]) do
      st = if is_map(prev) and (prev["offset"] || 0) <= size, do: prev, else: %{"offset" => 0, "count" => 0}

      try do
        read_from(io, size, rx, st, @budget)
      after
        File.close(io)
      end
    else
      {:error, why} -> {:error, inspect(why)}
    end
  end

  defp read_from(_io, size, _rx, %{"offset" => off} = st, _left) when off >= size, do: {:ok, st, true}
  defp read_from(_io, _size, _rx, st, left) when left <= 0, do: {:ok, st, false}

  defp read_from(io, size, rx, %{"offset" => off} = st, left) do
    case :file.pread(io, off, min(@chunk, size - off)) do
      {:ok, data} ->
        # only complete lines count; the tail of an unfinished last line waits unless it ends the file
        cut =
          case :binary.matches(data, "\n") do
            [] -> if off + byte_size(data) >= size, do: byte_size(data), else: 0
            ms -> if off + byte_size(data) >= size, do: byte_size(data), else: elem(List.last(ms), 0) + 1
          end

        if cut == 0 do
          # one line longer than a chunk: scan it as is so the scan never stalls
          {:ok, add(st, data, rx, byte_size(data)), off + byte_size(data) >= size}
        else
          st = add(st, binary_part(data, 0, cut), rx, cut)
          read_from(io, size, rx, st, left - cut)
        end

      :eof ->
        {:ok, st, true}

      {:error, why} ->
        {:error, inspect(why)}
    end
  end

  defp add(st, bytes, rx, n) do
    hits = bytes |> valid() |> String.split("\n") |> Enum.filter(&Regex.match?(rx, &1))

    st
    |> Map.update!("offset", &(&1 + n))
    |> Map.update("count", length(hits), &(&1 + length(hits)))
    |> Map.update("first", List.first(hits), &(&1 || List.first(hits)))
  end

  @doc """
  One result line per output path (see the moduledoc) and the new scan state (path => state). With the owner's
  folders unknown (`roots` nil) nothing is scanned and no line is given, so the verdict waits (never done)
  instead of failing on a transient lookup.
  """
  def lines(paths, roots, cwd, markers, state \\ %{})
  def lines(_paths, nil, _cwd, _markers, state), do: {[], state}

  def lines(paths, roots, cwd, markers, state) do
    rx = marker_regex(markers)
    state = state || %{}

    Enum.map_reduce(List.wrap(paths), state, fn p, acc ->
      case scan(p, roots, cwd, rx, acc[p]) do
        {:ok, st, false} ->
          {"output #{p}: markers=scanning (#{st["offset"]} bytes read)", Map.put(acc, p, st)}

        {:ok, %{"count" => 0} = st, true} ->
          {"output #{p}: markers=0", Map.put(acc, p, st)}

        {:ok, st, true} ->
          {~s(output #{p}: markers=#{st["count"]} first="#{Core.truncate(st["first"], 120)}"), Map.put(acc, p, st)}

        {:error, :missing} ->
          {"output #{p}: markers=missing", Map.delete(acc, p)}

        {:error, why} ->
          {"output #{p}: markers=refused (#{why})", acc}
      end
    end)
  end

  @doc """
  The `files <dir>/<glob>: <n>/<count>` result line of an outputs count (`%{"dir", "glob", "count"}`): the files
  matching `glob` in `dir`, inside the owner's folders only (`refused (why)` otherwise, no line with `roots` nil).
  """
  def files_line(%{"dir" => dir, "glob" => glob, "count" => count}, roots, cwd) when roots != nil do
    label = "files #{Path.join(dir, glob)}"

    case Core.contained(dir, roots, cwd) do
      {:ok, real} -> "#{label}: #{length(Path.wildcard(Path.join(real, glob)))}/#{count}"
      {:error, "missing"} -> "#{label}: 0/#{count}"
      {:error, why} -> "#{label}: refused (#{why})"
    end
  end

  def files_line(_files, _roots, _cwd), do: nil

  # invalid UTF-8 (binary output) is scanned byte-wise with the invalid parts dropped
  defp valid(data) do
    if String.valid?(data),
      do: data,
      else: data |> String.chunk(:valid) |> Enum.filter(&String.valid?/1) |> Enum.join()
  end
end
