defmodule Polianka.Broker.Enrich do
  @moduledoc """
  What the check task adds to a validated request before the broker decides on it, in the task's
  own process (git, size scans and path walks can be slow): refusal of an upload that would send
  a masked credential file, `"regenerable"` (the reason a delete needs no approval, else nil) and
  the `"preview"` shown on the approver's card.
  """
  alias Polianka.Broker.{Check, Glue, JobsCap, Preview, Regenerable, Safeguard}

  @doc """
  `{:ok, request}` with the keys regenerable and preview added, or `{:error, message}`.
  `opts[:broker]` is the broker server (for the jobs caps).
  """
  def run(r, session, roots, opts \\ []) do
    with nil <- refusal(r),
         :ok <- JobsCap.check(r, opts) do
      {:ok, add(r, context(session, roots))}
    else
      {:error, msg} -> {:error, msg}
      msg when is_binary(msg) -> {:error, msg}
    end
  end

  defp refusal(%{"class" => "upload"} = r) do
    Safeguard.masked(Enum.uniq(r["paths"] ++ argv_files(r)))
  end

  defp refusal(_), do: nil

  defp argv_files(r), do: for(w <- tl(r["argv"]), p = Path.expand(w, r["cwd"]), File.exists?(p), do: p)

  defp add(%{"class" => "data_delete"} = r, ctx) do
    case Regenerable.reason(r["paths"], ctx) do
      nil -> r |> Map.put("regenerable", nil) |> Map.put("preview", Preview.build(r, ctx))
      why -> Map.put(r, "regenerable", why)
    end
  end

  defp add(r, ctx), do: Map.put(r, "preview", Preview.build(r, ctx))

  @doc """
  The session's context for the checks: its writable `roots`, scratch dirs, private tmp and the
  topic folders. `:test_broker_ctx` (a function of the session id) replaces the live lookup in tests.
  """
  def context(session, roots) do
    base =
      case Polianka.Config.get(:test_broker_ctx) do
        f when is_function(f, 1) -> f.(session)
        _ -> live(session)
      end

    # a scratch dir only counts as the session's own when it lies in a root the session may write
    scratch = Enum.filter(base[:scratch] || [], fn d -> Enum.any?(roots, &Check.inside?(d, &1)) end)
    base |> Map.put(:roots, roots) |> Map.put(:scratch, scratch)
  end

  defp live(session) do
    info = Glue.session_info(session) || %{}
    folders = topic_folders()
    name = info["name"]

    folder_candidates =
      Enum.reject([folders[info["topic"]], repo_of(info["cwd"])], &is_nil/1)

    %{
      scratch:
        for(
          f <- folder_candidates,
          is_binary(name),
          Polianka.PathSafe.valid_name?(name),
          do: Path.join([f, "dev", "sessions", name])
        ),
      tmp: List.wrap(private_tmp(session)),
      topic_folders: folders
    }
  end

  # the repo a work tree cwd belongs to: the part before dev/worktrees/<name>
  defp repo_of(cwd) when is_binary(cwd) do
    case Regex.run(~r{^(.*)/dev/worktrees/[^/]+(?:/|$)}, cwd) do
      [_, repo] -> repo
      _ -> cwd
    end
  end

  defp repo_of(_), do: nil

  defp topic_folders do
    for {_id, s} <- sessions(),
        s["role"] in ["manager", "root"],
        is_binary(s["topic"]),
        is_binary(s["cwd"]),
        into: %{} do
      {s["topic"], s["cwd"]}
    end
  end

  defp private_tmp(session) do
    Glue.private_tmp(session)
  catch
    :exit, _ -> nil
  end

  defp sessions do
    Polianka.Edge.Runtime.sessions()
  catch
    :exit, _ -> %{}
  end
end
