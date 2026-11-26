defmodule Polianka.Jcode.Daemon.Lost do
  @moduledoc "Notes left when a relaunch kills a session's kernels and background processes."
  alias Polianka.Fs
  alias Polianka.Jcode.Daemon.{Bridge, Procs}

  @doc "Before an unavoidable relaunch: remember what the session will lose, for a one-line notice after it reconnects."
  def note_lost(run, why) do
    case Procs.child_procs(run) do
      [] ->
        :ok

      kids ->
        details = for {pid, _} <- kids, d = proc_detail(pid), do: d

        body =
          JSON.encode!(%{
            "why" => why,
            "procs" => Enum.map(kids, &elem(&1, 1)),
            "details" => details,
            "at" => System.system_time(:millisecond)
          })

        Polianka.Persist.put_bytes(:run_file, Path.join(run, "relaunch-note.json"), body)
    end
  rescue
    _ -> :ok
  end

  # One process the reap will end: its command, when it started, the tail of its output (when stdout is a file).
  def proc_detail(pid), do: Polianka.Safe.run(:daemon_proc_detail, fn -> do_proc_detail(pid) end, nil)

  def do_proc_detail(pid) do
    cmd =
      case File.read("/proc/#{pid}/cmdline") do
        {:ok, c} -> c |> String.split(<<0>>, trim: true) |> Enum.join(" ") |> String.slice(0, 300)
        _ -> nil
      end

    if cmd do
      %{"cmd" => cmd, "started" => started_at(pid), "tail" => out_tail(pid)}
    end
  end

  def started_at(pid) do
    with {:ok, ticks} <- Bridge.start_time(pid),
         {t, _} <- Integer.parse(ticks),
         {:ok, stat} <- File.read("/proc/stat"),
         [_, b] <- Regex.run(~r/^btime (\d+)/m, stat) do
      (String.to_integer(b) + div(t, 100)) |> DateTime.from_unix!() |> DateTime.to_iso8601()
    else
      _ -> nil
    end
  end

  def out_tail(pid), do: Polianka.Safe.run(:daemon_out_tail, fn -> do_out_tail(pid) end, nil)

  def do_out_tail(pid) do
    with {:ok, f} <- File.read_link("/proc/#{pid}/fd/1"),
         true <- String.starts_with?(f, "/"),
         {:ok, %{type: :regular, size: size}} <- File.stat(f),
         {:ok, io} <- File.open(f, [:read, :binary]) do
      try do
        {:ok, _} = :file.position(io, max(size - 400, 0))

        case IO.binread(io, 400) do
          b when is_binary(b) ->
            b |> String.replace(~r/[^\x09\x0a\x20-\x7e]/u, "") |> String.trim() |> String.slice(-300, 300)

          _ ->
            nil
        end
      after
        File.close(io)
      end
    else
      _ -> nil
    end
  end

  @doc "The relaunch note left by `note_lost/2`, removed once read; nil when none."
  def take_lost_note(run) do
    f = Path.join(run, "relaunch-note.json")
    with {:ok, b} <- Fs.read(f), _ <- File.rm(f), {:ok, %{} = m} <- JSON.decode(b), do: m, else: (_ -> nil)
  end

  @doc "The one-line notice for a session whose kernels and background processes died in a relaunch."
  def lost_text(%{"why" => cause, "details" => [_ | _] = ds}) do
    lines =
      for d <- Enum.take(ds, 6) do
        "- `#{d["cmd"]}`" <>
          if(d["started"], do: " (started #{d["started"]})", else: "") <>
          if(d["tail"] not in [nil, ""], do: "; last output: #{inspect(d["tail"])}", else: "")
      end

    "[polianka] Your sandbox was relaunched because #{cause}. These processes were ended and are not restarted; " <>
      "restart what you still need:\n" <>
      Enum.join(lines, "\n") <> if(length(ds) > 6, do: "\n- and #{length(ds) - 6} more", else: "")
  end

  def lost_text(%{"why" => why, "procs" => procs}) do
    "[polianka] Your sandbox was relaunched because #{why}; your ipython kernel and background processes " <>
      "from before are gone (#{Enum.join(Enum.take(procs, 4), "; ")}#{if length(procs) > 4, do: "; …"}). Restart what you still need."
  end

  def lost_text(_), do: nil
end
