defmodule PoliankaWeb.Actions.Jobs do
  @moduledoc """
  The jobs dialog: tail a job log, stop a job.
  """
  alias PoliankaWeb.Actions.Cmd
  alias PoliankaWeb.Read

  # ------------------------------------------------------------------ jobs dialog A: job_tail / job_stop
  # Host contract (polianka TS host, jcode-host.ts run()): node rpc {type: "job_tail", id, lines} answers
  # {lines: [..]} or {text}; {type: "job_stop", id} stops a bg task (SIGTERM) or a swarm worker (cancel).
  # An older host answers "unsupported host_cmd job_tail": the sheet then shows the job's last line.

  @tail_max_bytes 256 * 1024
  # a command the host refused, the queue gave up on (dead) or whose deadline passed
  @failed ["failed", "dead", "expired"]

  @doc """
  The tail of one job's output (`job` = `Read.Jobs.job/2` map, `nid` = its session), at most `lines` lines:
  a readable `log_path` is read here; otherwise the owner's host is asked (rpc job_tail, bg tasks and swarm
  workers); a watch without a log falls back to its last check digest.
  `{:ok, %{lines: [String.t()], source: "file" | "host" | "last check"}}` or `{:error, why}`.
  """
  def job_tail(nid, job, lines \\ 40, opts \\ []) do
    path = job["log_path"]
    # bug review MED: only a log inside the owning session's folders is read from the hub FS
    real = is_binary(path) and path != "" and readable_log(nid, path, opts)

    cond do
      is_binary(real) and File.regular?(real) ->
        {:ok, %{lines: tail_file(real, lines), source: "file"}}

      job["kind"] in ["bg", "worker"] ->
        host_tail(nid, job["jid"], lines, opts)

      true ->
        digest = get_in(job, ["row", "last_digest"])

        if is_binary(digest) and digest != "",
          do: {:ok, %{lines: digest |> String.split("\n") |> Enum.take(-lines), source: "last check"}},
          else: {:error, :no_output}
    end
  end

  defp readable_log(nid, path, opts) do
    scope_of = Keyword.get(opts, :scope_of, &Polianka.Edge.Runtime.HostDeps.scope_of/1)

    sc =
      try do
        scope_of.(nid)
      catch
        _, _ -> nil
      end

    # the scope lookup answers {:ok, scope} or {:error, why}: an unknown scope reads nothing
    sc = if match?({:ok, %{}}, sc), do: elem(sc, 1), else: sc

    with %{roots: roots} <- sc,
         {:ok, real} <- Polianka.Watches.Core.contained(path, roots, nil) do
      real
    else
      _ -> nil
    end
  end

  @doc false
  def tail_file(path, lines) do
    with {:ok, %{size: size}} <- File.stat(path),
         {:ok, f} <- File.open(path, [:read, :binary]) do
      try do
        n = min(size, @tail_max_bytes)
        {:ok, bin} = :file.pread(f, size - n, n)
        ls = bin |> String.replace_invalid() |> String.split(~r/\r?\n/)
        ls = if n < size, do: tl(ls), else: ls
        ls = if List.last(ls) == "", do: Enum.drop(ls, -1), else: ls
        Enum.take(ls, -lines)
      rescue
        _ -> []
      after
        File.close(f)
      end
    else
      _ -> []
    end
  end

  defp host_tail(nid, jid, lines, opts) do
    case host_rpc(nid, %{"type" => "job_tail", "id" => jid, "lines" => lines}, opts) do
      {:ok, r} ->
        ls = r["lines"] || (is_binary(r["text"]) && String.split(r["text"], "\n")) || []
        {:ok, %{lines: Enum.take(ls, -lines), source: "host"}}

      e ->
        e
    end
  end

  @doc "Stop a bg task (`bg:<id>`) or a swarm worker (`swarm:<sid>`) of session `nid`: rpc job_stop to its host."
  @spec job_stop(String.t(), String.t(), keyword) :: {:ok, map} | {:error, term}
  def job_stop(nid, jid, opts \\ []) do
    if String.starts_with?(jid, "bg:") or String.starts_with?(jid, "swarm:"),
      do: host_rpc(nid, %{"type" => "job_stop", "id" => jid}, opts),
      else: {:error, {:bad_arg, "only bg tasks and swarm workers can be stopped"}}
  end

  @doc "Wait (≤ t ms) for a session command's answer: `{:ok, data}` when done, `{:error, reason}` when it failed or got no answer."
  def await_cmd(nid, id, t) do
    with {:ok, tid} <- Read.topic_of(nid, min(t, 5_000)) do
      case Cmd.safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        {:ok, %{"status" => s} = c} when s in ["ok", "applied"] ->
          {:ok, unwrap(c["data"] || c["result"])}

        {:ok, %{"status" => s} = c} when s in @failed ->
          {:error, failure(c)}

        {:ok, %{"status" => s} = c} when s in ["queued", "sent", "pending", nil] ->
          {:error, c["error"] || "no answer from the session's host"}

        {:ok, %{} = c} ->
          {:error, c["error"] || c["status"]}

        {:error, e} ->
          {:error, e}

        other ->
          {:error, other}
      end
    end
  end

  # a failure's reason: the error and the host's detail
  defp failure(c), do: Enum.join(Enum.reject([c["error"], c["detail"]], &(&1 in [nil, ""])), ": ")

  defp host_rpc(nid, rpc, opts) do
    t = Read.timeout(opts)

    with {:ok, tid} <- Read.topic_of(nid, t),
         {:ok, id} <- Cmd.cmd(tid, nid, "rpc", %{"rpc" => rpc}, opts) do
      case Cmd.safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        # a finished command keeps the host's answer in "data" and a failure's reason in "detail"
        {:ok, %{"status" => "ok"} = c} ->
          {:ok, unwrap(c["data"] || c["result"])}

        {:ok, %{"status" => s} = c} when s in @failed ->
          {:error, failure(c)}

        {:ok, %{} = c} ->
          {:error, c["error"] || c["status"]}

        {:error, e} ->
          {:error, e}

        other ->
          {:error, other}
      end
    end
  end

  defp unwrap(%{"data" => %{} = d}), do: d
  defp unwrap(%{} = r), do: r
  defp unwrap(_), do: %{}
end
