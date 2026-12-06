defmodule Polianka.EventStore.LockHolders do
  @moduledoc """
  Who holds a POSIX lock on a file (normally a topic's `topic.db`), read from `/proc/locks`.

  The store opens under the `unix-excl` VFS, so any other OS process with a SQLite connection on the file
  (an outside `sqlite3`, an agent's ipython kernel) makes `BEGIN IMMEDIATE` fail with "database is locked".
  `holders/2` names those processes, `classify/1` says whose they are, `describe/1` gives one line for
  node.log and pjcode, and `stop/2` sends SIGTERM to one of our strays (never SIGKILL).

  Classes: `:node` (a polianka BEAM), `:jcode` (a live jcode binary, never stopped), `:stray` (ours and safe
  to stop: the agent ipython kernel, the `sqlite3` CLI, a python script under `scripts/`) and `:other`.
  """
  import Bitwise

  @type holder :: %{
          pid: pos_integer(),
          type: String.t(),
          uid: integer() | nil,
          ppid: integer() | nil,
          cmd: String.t(),
          parent_cmd: String.t(),
          age_s: non_neg_integer() | nil
        }

  @hz 100

  @doc """
  The processes holding a lock on `path`, one entry per pid, without this OS process. `:unknown` when
  `/proc/locks` (or the file) cannot be read. `opts`: `locks:` (the text of /proc/locks), `proc:` (the proc
  dir, default "/proc"), `self:` (the pid to leave out, default `System.pid()`).
  """
  @spec holders(Path.t(), keyword()) :: [holder] | :unknown
  def holders(path, opts \\ []) do
    proc = opts[:proc] || "/proc"

    with {:ok, %File.Stat{inode: ino, major_device: dev}} <- File.stat(path),
         {:ok, text} <- locks_text(opts, proc) do
      me = to_string(opts[:self] || System.pid())

      text
      |> matching(ino, dev, me)
      |> Enum.map(fn {type, pid, _, _} -> info(String.to_integer(pid), type, proc) end)
    else
      _ -> :unknown
    end
  end

  # the /proc/locks entries on this inode and device, one per pid, without `me`
  defp matching(text, ino, dev, me) do
    text
    |> String.split("\n", trim: true)
    |> Enum.flat_map(&parse_line/1)
    |> Enum.filter(fn {_type, _pid, d, i} -> same_ino?(i, ino) and same_dev?(d, dev) end)
    |> Enum.reject(fn {_type, pid, _, _} -> pid == me or pid in ["-1", "0"] end)
    |> Enum.uniq_by(fn {_type, pid, _, _} -> pid end)
  end

  @doc """
  The holders of each `<topics_dir>/<id>/topic.db` that are not that topic's own node (the `os_pid` of its
  `topic.db.lease` mirror): `[{id, holder}]`, sorted by topic. A topic whose holders cannot be read is left out.
  `opts` as `holders/2`, plus `holders_fun` (path to holders) for tests.
  """
  @spec foreign(Path.t(), keyword()) :: [{String.t(), holder}]
  def foreign(topics_dir, opts \\ []) do
    # one read of /proc/locks for every topic
    opts =
      case locks_text(opts, opts[:proc] || "/proc") do
        {:ok, text} -> Keyword.put(opts, :locks, text)
        _ -> opts
      end

    fun = opts[:holders_fun] || (&holders(&1, opts))

    for db <- Enum.sort(Path.wildcard(Path.join([topics_dir, "*", "topic.db"]))),
        {list, own} = {fun.(db), lease_pid(db)},
        is_list(list),
        h <- list,
        h.pid != own,
        do: {db |> Path.dirname() |> Path.basename(), h}
  end

  defp lease_pid(db) do
    with {:ok, bin} <- File.read(db <> ".lease"),
         {:ok, %{"os_pid" => p}} <- JSON.decode(bin) do
      if is_integer(p), do: p, else: to_int(to_string(p))
    else
      _ -> nil
    end
  end

  defp locks_text(opts, proc) do
    case opts[:locks] do
      text when is_binary(text) -> {:ok, text}
      _ -> File.read(Path.join(proc, "locks"))
    end
  end

  # "1: POSIX  ADVISORY  READ 2983098 103:04:186663803 1073741826 1073742335"; blocked waiters ("1: -> POSIX ...")
  # do not hold the lock and are skipped.
  defp parse_line(line) do
    case String.split(line) do
      [_id, type, _adv, _rw, pid, dev_ino | _] when type != "->" ->
        case String.split(dev_ino, ":") do
          [maj, min, ino] -> parsed(type, pid, maj, min, ino)
          _ -> []
        end

      _ ->
        []
    end
  end

  defp parsed(type, pid, maj, min, ino) do
    with {ma, ""} <- Integer.parse(maj, 16), {mi, ""} <- Integer.parse(min, 16), {i, ""} <- Integer.parse(ino) do
      [{type, pid, {ma, mi}, i}]
    else
      _ -> []
    end
  end

  # File.Stat's major_device is the raw st_dev; /proc/locks prints its major:minor in hex.
  defp same_dev?({ma, mi}, dev) do
    major = (dev >>> 8 &&& 0xFFF) ||| (dev >>> 32 &&& bnot(0xFFF))
    minor = (dev &&& 0xFF) ||| (dev >>> 12 &&& bnot(0xFF))
    major == ma and minor == mi
  end

  # File.Stat's inode is the low 32 bits of the file id; on NFS the file id is 64 bits and /proc/locks prints all of
  # them. Both sides are compared on their low 32 bits, so a lock on the file is found on either filesystem.
  defp same_ino?(lock_ino, ino), do: (lock_ino &&& 0xFFFFFFFF) == (ino &&& 0xFFFFFFFF)

  defp info(pid, type, proc) do
    {ppid, start} = stat(proc, pid)

    %{
      pid: pid,
      type: type,
      uid: uid(proc, pid),
      ppid: ppid,
      cmd: cmdline(proc, pid),
      parent_cmd: if(ppid, do: cmdline(proc, ppid), else: ""),
      age_s: age(proc, start)
    }
  end

  defp cmdline(proc, pid) do
    case File.read(Path.join([proc, to_string(pid), "cmdline"])) do
      {:ok, b} -> b |> String.split(<<0>>, trim: true) |> Enum.join(" ")
      _ -> ""
    end
  end

  # Fields after the ")" that closes comm: state, ppid, ... starttime is the 20th.
  defp stat(proc, pid) do
    with {:ok, b} <- File.read(Path.join([proc, to_string(pid), "stat"])),
         [_ | _] = ms <- :binary.matches(b, ")"),
         {pos, 1} = List.last(ms),
         fields = String.split(binary_part(b, pos + 1, byte_size(b) - pos - 1)),
         [_state, ppid | _] <- fields,
         start when is_binary(start) <- Enum.at(fields, 19) do
      {to_int(ppid), to_int(start)}
    else
      _ -> {nil, nil}
    end
  end

  defp uid(proc, pid) do
    with {:ok, b} <- File.read(Path.join([proc, to_string(pid), "status"])),
         [_, u] <- Regex.run(~r/^Uid:\s+(\d+)/m, b) do
      String.to_integer(u)
    else
      _ -> nil
    end
  end

  defp age(_proc, nil), do: nil

  defp age(proc, start) do
    with {:ok, b} <- File.read(Path.join(proc, "uptime")), [up | _] <- String.split(b), {s, _} <- Float.parse(up) do
      max(trunc(s - start / @hz), 0)
    else
      _ -> nil
    end
  end

  defp to_int(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  @doc "Whose process `holder` is: `:node`, `:jcode`, `:stray` (ours, safe to stop) or `:other`."
  @spec classify(holder) :: :node | :jcode | :stray | :other
  def classify(%{cmd: cmd}) do
    argv = String.split(cmd)
    bin = Path.basename(List.first(argv) || "")

    cond do
      String.contains?(cmd, "beam.smp") and String.contains?(cmd, "polianka") -> :node
      bin == "jcode" -> :jcode
      String.contains?(cmd, "ipython_driver.py") or String.contains?(cmd, "ipykernel") -> :stray
      bin == "sqlite3" -> :stray
      String.starts_with?(bin, "python") and Enum.any?(argv, &Regex.match?(~r{(^|/)scripts/\S+\.py$}, &1)) -> :stray
      true -> :other
    end
  end

  @doc "One line naming `holder`: pid, command, age, parent, whose it is and how to stop it."
  @spec describe(holder) :: String.t()
  def describe(h) do
    parent = if h.ppid, do: ", parent #{h.ppid} #{short(h.parent_cmd, 40)}", else: ""
    "pid #{h.pid} (#{short(compact(h.cmd), 120)}, up #{age_text(h.age_s)}#{parent}): #{what(h)}"
  end

  defp what(h) do
    case {classify(h), h.cmd} do
      {:node, _} -> "a polianka node (stop the node: bin/polianka-node stop)"
      {:jcode, _} -> "a live jcode, not stopped (close it or ask Lili)"
      {:stray, c} -> "#{stray_kind(c)}; stop it with: kill #{h.pid}"
      {:other, _} -> "not ours to stop (stop it or ask Lili)"
    end
  end

  defp stray_kind(cmd) do
    cond do
      String.contains?(cmd, "ipython_driver.py") or String.contains?(cmd, "ipykernel") -> "an agent ipython kernel"
      cmd |> String.split() |> List.first("") |> Path.basename() == "sqlite3" -> "a sqlite3 shell"
      true -> "a polianka script"
    end
  end

  # absolute paths as basenames: "python3 ipython_driver.py" says more in 120 cells than a full uv cache path
  defp compact(cmd) do
    cmd |> String.split(" ") |> Enum.map_join(" ", &if(String.starts_with?(&1, "/"), do: Path.basename(&1), else: &1))
  end

  defp short(s, n) do
    s = if s == "", do: "?", else: s
    if String.length(s) > n, do: String.slice(s, 0, n - 1) <> "…", else: s
  end

  defp age_text(nil), do: "?"
  defp age_text(s) when s >= 3600, do: "#{div(s, 3600)}h#{pad(div(rem(s, 3600), 60))}m"
  defp age_text(s) when s >= 60, do: "#{div(s, 60)}m#{pad(rem(s, 60))}s"
  defp age_text(s), do: "#{s}s"

  defp pad(n), do: n |> to_string() |> String.pad_leading(2, "0")

  @doc """
  SIGTERM a stray `holder` of ours (same uid as this process) and wait up to `wait_ms` (2 s) for it to let
  go of `path:` (or to exit when no path is given). `:stopped`, or `{:error, why}` when it is not a stray of
  ours or still holds on. Never sends SIGKILL.
  """
  @spec stop(holder, keyword()) :: :stopped | {:error, term}
  def stop(h, opts \\ []) do
    proc = opts[:proc] || "/proc"

    cond do
      classify(h) != :stray ->
        {:error, :not_a_stray}

      h.uid == nil or h.uid != uid(proc, opts[:self] || System.pid()) ->
        {:error, :other_user}

      true ->
        System.cmd("kill", ["-TERM", to_string(h.pid)], stderr_to_stdout: true, env: Polianka.SafeEnv.env())
        wait_gone(h.pid, opts, Keyword.get(opts, :wait_ms, 2_000))
    end
  end

  defp wait_gone(pid, opts, left) do
    cond do
      not holds?(pid, opts) ->
        :stopped

      left <= 0 ->
        {:error, :still_holding}

      true ->
        receive do
        after
          100 -> wait_gone(pid, opts, left - 100)
        end
    end
  end

  defp holds?(pid, opts) do
    case opts[:path] do
      nil ->
        File.dir?(Path.join(opts[:proc] || "/proc", to_string(pid)))

      path ->
        case holders(path, Keyword.take(opts, [:proc, :self])) do
          :unknown -> File.dir?("/proc/#{pid}")
          hs -> Enum.any?(hs, &(&1.pid == pid))
        end
    end
  end
end
