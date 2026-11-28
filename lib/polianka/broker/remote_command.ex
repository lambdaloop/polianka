defmodule Polianka.Broker.RemoteCommand do
  @moduledoc """
  A "host: prog" jobs grant names one program, but `ssh host "bsub x; anything"` hands the remote shell the
  whole string, and ssh options such as ProxyCommand or -F run local commands. `safe?/1` is false for such a
  request: a standing grant never covers it, so it asks.
  """

  # ssh options that take a value
  @ssh_arg_flags ~w(-o -i -p -l -J -F -E -L -R -D -b -c -m -S -w -B)
  def arg_flags, do: @ssh_arg_flags

  @spec safe?([String.t()] | term) :: boolean
  def safe?([c | rest]) do
    if Path.basename(c) == "ssh" do
      {opts, _host, cmd} = split(rest, [])
      not Enum.any?(opts, &Regex.match?(~r/command|^-F|include/i, &1)) and not shell_active?(Enum.join(cmd, " "))
    else
      true
    end
  end

  def safe?(_), do: true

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
end
