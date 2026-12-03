defmodule Polianka.Edge.Runtime.LaunchCheck do
  @moduledoc """
  The invariants of a session launch, checked before its daemon is started (`Launch.launch_attempt/4`):

    * the working folder is a non-empty absolute path
    * the sandbox binds match the access record: every existing folder the record grants for writing is writable in
      the built sandbox (`Polianka.Sandbox.SelfTest.bind_gaps/2`), so a recorded grant is never silently read-only

  A violation refuses the launch with an error that names it (the launch is reported failed, not run with less access
  than recorded) and writes an `access.failed` audit row. A bind gap also wakes the topic manager
  (`AccessWake.launch_refused/3`), since the session never started. A launch that passes writes an `access.bound` row
  that the access timeline shows. `launch_bind_check: false` skips the bind check only.
  """
  alias Polianka.Access.Audit
  alias Polianka.Edge.Runtime.AccessWake
  alias Polianka.Sandbox.SelfTest

  @doc """
  `:ok`, or `{:error, reason}` for the launch of session row `s` with the daemon options `opts`. `o` holds test hooks:
  `:build` (the sandbox builder) and `:manager` (see `AccessWake.launch_refused/3`).
  """
  def run(s, opts, o \\ %{}) do
    case binds(opts[:sandbox], o[:build] || (&Polianka.Sandbox.build/1)) do
      :ok ->
        bound(s["id"], opts[:sandbox])
        :ok

      {:error, reason} = gap ->
        AccessWake.launch_refused(s["id"], reason, o)
        refuse(s, gap)
    end
  end

  @doc "`:ok` when the working folder `cwd` of the launch of session row `s` is a non-empty absolute path."
  def cwd(s, cwd), do: refuse(s, check_cwd(cwd))

  defp refuse(_, :ok), do: :ok

  defp refuse(s, {:error, reason}) do
    Audit.emit("access.failed", s["id"], "launch refused: #{reason}", %{"stage" => "launch"})
    {:error, "launch refused: #{reason}"}
  end

  defp check_cwd(cwd) when is_binary(cwd) and cwd != "" do
    if Path.type(cwd) == :absolute,
      do: :ok,
      else: {:error, "the working folder #{inspect(cwd)} is not an absolute path"}
  end

  defp check_cwd(cwd), do: {:error, "the working folder is empty (#{inspect(cwd)})"}

  @doc "`:ok` when every existing folder of the access record's write grants is writable in the sandbox built from it."
  def binds(inp, build \\ &Polianka.Sandbox.build/1)

  def binds(inp, build) when is_map(inp) or is_list(inp) do
    inp = Map.new(inp)

    if Polianka.Config.get(:launch_bind_check) == false do
      :ok
    else
      case SelfTest.bind_gaps(inp, build.(Map.put(inp, :argv, []))) do
        [] -> :ok
        gaps -> {:error, "the sandbox does not bind writable what the access record grants: " <> names(gaps)}
      end
    end
  end

  def binds(_, _), do: :ok

  defp names(gaps), do: Enum.map_join(gaps, ", ", &String.replace_prefix(&1.name, "bind ", ""))

  defp bound(sid, inp) when is_map(inp) or is_list(inp) do
    acc = Map.new(Map.new(inp)[:access] || %{}, fn {k, v} -> {to_string(k), v} end)
    n = length(List.wrap(acc["write"])) + length(List.wrap(acc["data_write"]))
    Audit.emit("access.bound", sid, "the sandbox binds match the access record (#{n} writable grants)")
  end

  defp bound(_, _), do: :ok
end
