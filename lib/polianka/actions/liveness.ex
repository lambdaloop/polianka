defmodule Polianka.Actions.Liveness do
  @moduledoc """
  Is the process that runs an action still there? An identity is an OS pid plus what makes it unique over
  time: the machine's boot id (a reboot reuses pids) and the process start time in clock ticks since boot
  (`/proc/<pid>/stat` field 22; a recycled pid has another start time).

  `alive?/1` answers `true` only when all recorded parts match; an identity without a pid is never alive (a
  legacy record that kept no pid cannot be checked, so it is treated as gone, not waited for).
  """

  @type ident :: %{optional(String.t()) => term()}

  @doc "This machine's boot id (`/proc/sys/kernel/random/boot_id`), or nil where there is none."
  def boot_id do
    case File.read("/proc/sys/kernel/random/boot_id") do
      {:ok, b} -> String.trim(b)
      _ -> nil
    end
  end

  @doc "The start time of `pid` in clock ticks since boot, or nil when it does not run (zombies count as gone)."
  def start_ticks(pid) when is_integer(pid) and pid > 0 do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         # the comm field may hold spaces and parens: the fields after it follow the last ")"
         {pos, 1} <- List.last(:binary.matches(stat, ")")),
         rest = binary_part(stat, pos + 1, byte_size(stat) - pos - 1),
         [state | fields] <- String.split(rest),
         false <- state in ["Z", "X"],
         {ticks, ""} <- Integer.parse(Enum.at(fields, 18) || "") do
      ticks
    else
      _ -> nil
    end
  end

  def start_ticks(_), do: nil

  @doc "The identity of `pid` now (this VM when no pid is given): `os_pid`, `boot_id`, `start_ticks`."
  def ident(pid \\ nil) do
    pid = pid || String.to_integer(System.pid())
    %{"os_pid" => pid, "boot_id" => boot_id(), "start_ticks" => start_ticks(pid)}
  end

  @doc "`{:alive, ident}` or `{:gone, why}` for a recorded identity."
  def check(%{} = id) do
    pid = id["os_pid"]
    boot = boot_id()
    ticks = start_ticks(pid)

    cond do
      not is_integer(pid) ->
        {:gone, "no os pid was recorded"}

      is_binary(id["boot_id"]) and is_binary(boot) and id["boot_id"] != boot ->
        {:gone, "the machine rebooted since it started (pid #{pid})"}

      ticks == nil ->
        {:gone, "pid #{pid} is not running"}

      is_integer(id["start_ticks"]) and id["start_ticks"] != ticks ->
        {:gone, "pid #{pid} is another process now"}

      true ->
        {:alive, id}
    end
  end

  def check(_), do: {:gone, "no os pid was recorded"}

  @doc "`true` when `check/1` says alive."
  def alive?(id), do: match?({:alive, _}, check(id))
end
