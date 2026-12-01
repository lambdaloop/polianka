defmodule JcodeSupervisor.ReloadMarker do
  @moduledoc """
  The reload marker `<runtime_dir>/jcode.reload` that jcode clients read while they wait for a reload (owned by
  jcode Rust; format `{request_id, hash, phase, pid, timestamp, detail?}`).

  Under supervision the old Rust process hands its `starting` marker to this VM's pid (`JCODE_SUPERVISOR_PID`)
  before it exits, and the next generation advances it to `socket_ready`. The supervisor writes the marker in one
  case only: a reload failed (the new binary could not start, exited before its `hello`, or sent no valid `hello`
  in time). It then rewrites it as `phase: "failed"` with the reason, keeping the request id and hash, so a
  waiting client shows why instead of a dead pid.

  The runtime dir is resolved like jcode Rust: `JCODE_RUNTIME_DIR`, else `XDG_RUNTIME_DIR`, else
  `<tmp>/jcode-<euid>`. `env` entries (`{name, value}`, the extra Rust env) take precedence over the VM's own.
  """

  require Logger

  @doc "Path of the marker for the given extra env."
  @spec path([{String.t(), String.t() | nil}]) :: String.t()
  def path(env \\ []) do
    get = fn name ->
      case List.keyfind(env, name, 0) do
        {_, value} -> value
        nil -> System.get_env(name)
      end
    end

    dir =
      Enum.find_value(["JCODE_RUNTIME_DIR", "XDG_RUNTIME_DIR"], &non_empty(get.(&1))) ||
        Path.join(System.tmp_dir!(), "jcode-#{euid()}")

    Path.join(dir, "jcode.reload")
  end

  @doc """
  Marks the reload as failed: `binary` is the reload target, `reason` any term. Returns `:ok` or `{:error, reason}`
  (logged; a marker write must never stop the supervisor from stopping).
  """
  @spec fail(String.t() | nil, term(), [{String.t(), String.t() | nil}]) :: :ok | {:error, term()}
  def fail(binary, reason, env \\ []) do
    file = path(env)
    old = read(file)

    marker = %{
      "request_id" => Map.get(old, "request_id", "supervisor"),
      "hash" => Map.get(old, "hash", "unknown"),
      "phase" => "failed",
      "pid" => String.to_integer(System.pid()),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "detail" => "reload into #{binary || "?"} failed: #{describe(reason)}"
    }

    tmp = file <> ".supervisor-tmp"

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(tmp, JSON.encode!(marker)),
         :ok <- File.rename(tmp, file) do
      :ok
    else
      {:error, why} = err ->
        File.rm(tmp)
        Logger.warning("jcode-supervisor: cannot write the failed reload marker #{file}: #{inspect(why)}")
        err
    end
  end

  @doc false
  def describe(:hello_deadline), do: "no valid hello from the new jcode in time"
  def describe({:rust_exited, code, _phase}), do: "the new jcode exited with status #{code} before its hello"
  def describe({:spawn_failed, why}), do: "cannot start it (#{inspect(why)})"
  def describe(other), do: inspect(other)

  defp read(file) do
    with {:ok, text} <- File.read(file),
         {:ok, %{} = map} <- JSON.decode(text) do
      map
    else
      _ -> %{}
    end
  end

  defp non_empty(v) when is_binary(v) and v != "", do: v
  defp non_empty(_), do: nil

  defp euid do
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {out, 0} -> String.trim(out)
      _ -> "0"
    end
  rescue
    _ -> "0"
  end
end
