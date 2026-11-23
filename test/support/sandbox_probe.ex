defmodule Polianka.TestSandbox do
  @moduledoc """
  Probes once whether nested unprivileged bwrap works here (it does not inside another
  user-namespace sandbox). test_helper excludes `@tag :bwrap` tests when it does not.
  """

  @key {__MODULE__, :bwrap}

  @doc "nil when bwrap can create a user namespace here, else the reason."
  def bwrap_unusable do
    case :persistent_term.get(@key, :unprobed) do
      :unprobed ->
        r = probe()
        :persistent_term.put(@key, r)
        r

      r ->
        r
    end
  end

  defp probe do
    case System.find_executable("bwrap") do
      nil ->
        "bwrap not on PATH"

      bwrap ->
        argv = ["--ro-bind", "/", "/", "--dev", "/dev", "--unshare-user", "--unshare-pid", "--", "true"]

        case System.cmd(bwrap, argv, stderr_to_stdout: true) do
          {_, 0} -> nil
          {out, rc} -> "bwrap exit #{rc}: #{String.trim(out)}"
        end
    end
  rescue
    e -> "bwrap probe raised: #{Exception.message(e)}"
  end
end
