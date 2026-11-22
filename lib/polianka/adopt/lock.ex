defmodule Polianka.Adopt.Lock do
  @moduledoc """
  The TS `root.lock` (ext/src/runtime/locks.ts) held by this BEAM while a topic
  is adopted, so no TS root or shadow (`watchShadow`) takes the topic back:
  TS treats a lock as live while its pid runs on this host and its
  `heartbeat_at` is under 60 s old. `Polianka.Edge.Runtime` rewrites the
  heartbeat every 15 s, as `RootLock` does. Same file shape and mode (0600).
  """
  alias Polianka.Adopt.TsTopic

  @stale_ms 60_000

  def new_gen, do: "elixir-adopt-" <> Integer.to_string(System.os_time(:millisecond), 36) <> "-" <> Integer.to_string(System.unique_integer([:positive]), 36)

  def info(gen, started \\ nil) do
    now = iso()
    %{"pid" => String.to_integer(System.pid()), "host" => TsTopic.hostname(), "gen" => gen,
      "started_at" => started || now, "heartbeat_at" => now, "tty" => nil}
  end

  def read(path), do: (case TsTopic.read_json(path) do {:ok, l} -> l; _ -> nil end)

  @doc "lockIsStale (locks.ts)."
  def stale?(l, now_ms \\ System.os_time(:millisecond))
  def stale?(%{"pid" => pid} = l, now_ms) when is_integer(pid) do
    cond do
      l["host"] == TsTopic.hostname() and TsTopic.live_pid(pid) == nil -> true
      true ->
        case DateTime.from_iso8601(to_string(l["heartbeat_at"])) do
          {:ok, dt, _} -> now_ms - DateTime.to_unix(dt, :millisecond) > @stale_ms
          _ -> true
        end
    end
  end
  def stale?(_, _), do: true

  def ours?(l, gen), do: is_map(l) and l["gen"] == gen and l["pid"] == String.to_integer(System.pid()) and l["host"] == TsTopic.hostname()

  @doc """
  Write our lock over the holder `expect` (a map read earlier, matched on pid
  and gen) or over nothing. Anything else holding it: `{:error, {:held, cur}}`.
  """
  def take(path, gen, expect) do
    cur = read(path)
    cond do
      cur == nil -> create(path, info(gen))
      ours?(cur, gen) -> write(path, info(gen, cur["started_at"]))
      is_map(expect) and cur["pid"] == expect["pid"] and cur["gen"] == expect["gen"] -> write(path, info(gen))
      true -> {:error, {:held, cur}}
    end
  end

  @doc """
  Heartbeat: rewrite if ours (gen; pid updated to this BEAM, so after a BEAM
  restart a lock nobody took is reacquired), else `{:error, {:lost, cur}}`.
  A missing lock is lost too: only its holder removes it, so someone else did.
  """
  def beat(path, gen) do
    case read(path) do
      nil -> {:error, {:lost, nil}}
      %{"gen" => ^gen} = cur -> write(path, info(gen, cur["started_at"]))
      cur -> {:error, {:lost, cur}}
    end
  end

  @doc "Remove the lock if it is ours (gen), like `RootLock.release`."
  def release(path, gen) do
    case read(path) do
      %{"gen" => ^gen} -> File.rm(path)
      _ -> :ok
    end
  end

  defp create(path, info) do
    File.mkdir_p!(Path.dirname(path))
    case File.open(path, [:write, :exclusive, :binary]) do
      {:ok, io} ->
        IO.binwrite(io, JSON.encode!(info))
        File.close(io)
        File.chmod(path, 0o600)
      {:error, :eexist} -> {:error, {:held, read(path)}}
      e -> e
    end
  end

  defp write(path, info) do
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"
    with :ok <- File.write(tmp, JSON.encode!(info)), :ok <- File.chmod(tmp, 0o600), do: File.rename(tmp, path)
  end

  defp iso, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
