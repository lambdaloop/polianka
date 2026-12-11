defmodule Polianka.Broker.RemoteCommand do
  @moduledoc """
  A "host: prog" jobs grant names one program, but `ssh host "bsub x; anything"` hands the remote shell the
  whole string, and ssh options such as ProxyCommand or -F run local commands. `safe?/1` is false for such a
  request: a standing grant never covers it, so it asks.
  """

  # ssh options that take a value
  @ssh_arg_flags ~w(-o -i -p -l -J -F -E -L -R -D -b -c -m -S -w -B -W -O -I -Q -e)
  def arg_flags, do: @ssh_arg_flags

  @spec safe?([String.t()] | term) :: boolean
  def safe?([c | rest]) do
    if ssh?(c) do
      {opts, _host, cmd} = split(rest, [])

      not Enum.any?(opts, &Regex.match?(~r/command|^-F|include/i, &1)) and not option_after_host?(cmd) and
        not shell_active?(Enum.join(cmd, " "))
    else
      true
    end
  end

  def safe?(_), do: true

  # OpenSSH keeps reading options after the host while the next word starts with "-"
  # (`ssh host -oProxyCommand=cmd bsub`), so such a word is never a program name
  defp option_after_host?(["-" <> _ | _]), do: true
  defp option_after_host?(_), do: false

  # system dirs whose programs a grant may name by their bare name; a program anywhere else is a path
  # the agent may have written, and matches only a grant that spells that path out
  @system_dirs ~w(/usr/bin /bin /usr/local/bin /usr/sbin /sbin /usr/local/sbin)

  @doc "Is `c` the ssh program: the bare name, or ssh in a system dir (never an agent-written `/x/ssh`)?"
  def ssh?(c), do: prog_name(c) == "ssh"

  @doc "A program word as a grant sees it: the bare name or a system-dir path's name; any other path stays whole."
  def prog_name(c) do
    c = to_string(c)
    if trusted_dir?(Path.dirname(c)) or not String.contains?(c, "/"), do: Path.basename(c), else: c
  end

  defp trusted_dir?(dir), do: dir in @system_dirs or lsf_bin?(dir)

  # the cluster's LSF install (/misc/lsf/<version>/<arch>/bin) is trusted like a system dir; a dot segment
  # could walk out of it (/misc/lsf/../../home/x/bin), so the dir must be spelt without one
  defp lsf_bin?(dir) do
    case Path.split(dir) do
      ["/", "misc", "lsf" | rest] ->
        rest != [] and List.last(rest) == "bin" and not Enum.any?(rest, &(&1 in [".", ".."]))

      _ ->
        false
    end
  end

  defp split([f, v | rest], acc) when f in @ssh_arg_flags, do: split(rest, [v, f | acc])
  defp split(["-" <> _ = o | rest], acc), do: split(rest, [o | acc])
  defp split([host | cmd], acc), do: {acc, host, cmd}
  defp split([], acc), do: {acc, "", []}

  # does the string chain, pipe, redirect, substitute or background a command outside quotes?
  defp shell_active?(str), do: scan(String.graphemes(str), :none)

  defp scan([], _), do: false
  defp scan(["'" | r], :none), do: scan(r, :sq)
  defp scan(["'" | r], :sq), do: scan(r, :none)
  defp scan([_ | r], :sq), do: scan(r, :sq)
  defp scan(["\\", _ | r], st), do: scan(r, st)
  defp scan(["\"" | r], :none), do: scan(r, :dq)
  defp scan(["\"" | r], :dq), do: scan(r, :none)
  defp scan(["`" | _], _), do: true
  defp scan(["$", "(" | _], _), do: true
  defp scan([c | _], :none) when c in [";", "&", "|", "<", ">", "(", ")", "\n", "\r"], do: true
  defp scan([_ | r], st), do: scan(r, st)

  # expansion, chaining, globs, comments and escapes need a shell: such a line is never split into words
  @plain_bad ~r/[$`;&|<>()\n\r*?\[\]{}~#\\]/

  @doc """
  The words of one plain shell command line (`scp -r a "b c" h:/x` gives `["scp", "-r", "a", "b c", "h:/x"]`),
  or `:error` when the line needs a shell: expansion, chaining, globs, comments, escapes or unbalanced quotes.
  A word that mixes both quote kinds is refused, so dropping the quote characters is exact.
  """
  @spec plain_words(term) :: {:ok, [String.t()]} | :error
  def plain_words(s) when is_binary(s) do
    if Regex.match?(@plain_bad, s), do: :error, else: split_words(String.trim(s), [])
  end

  def plain_words(_), do: :error

  defp split_words("", acc), do: {:ok, Enum.reverse(acc)}

  defp split_words(s, acc) do
    case Regex.run(~r/\A((?:'[^']*'|"[^"]*"|[^\s'"])+)(?:\s+|\z)(.*)\z/s, s) do
      [_, word, rest] ->
        if String.contains?(word, "'") and String.contains?(word, "\""),
          do: :error,
          else: split_words(rest, [String.replace(word, ["'", "\""], "") | acc])

      _ ->
        :error
    end
  end
end
