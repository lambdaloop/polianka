defmodule Polianka.Broker.Gh do
  @moduledoc """
  The GitHub CLI as a publish capability. `gh pr create`, `gh issue comment`, `gh release create`, `gh workflow run`
  and a writing `gh api repos/O/R/...` publish to the repo they name (`-R O/R`, the api path, or the cwd's
  `origin`), like a `git push` to it. Reads (`gh pr view`, `gh repo view`, `gh issue list`, a GET `gh api`)
  need no grant. Anything else (`gh repo delete|edit|create`, `gh api -X DELETE`, extensions, aliases, a
  merge that deletes the branch, `--hostname`) is neither, so it asks.
  """

  alias Polianka.Broker.{Creds, RemoteCommand}

  @read %{
    "repo" => ~w(view list),
    "pr" => ~w(view list status checks diff),
    "issue" => ~w(view list status),
    "release" => ~w(view list),
    "run" => ~w(view list),
    "workflow" => ~w(view list),
    "auth" => ~w(status)
  }
  @write %{
    "pr" => ~w(create merge edit comment close reopen ready review),
    "issue" => ~w(create comment edit close reopen),
    "release" => ~w(create upload edit),
    "workflow" => ~w(run),
    "run" => ~w(rerun cancel)
  }
  @field_flags ~w(-f -F --field --raw-field --input)

  @doc "True when the argv is a gh call that only reads."
  def read?(argv) do
    case parse(argv) do
      {:ok, ["status"], _} -> true
      {:ok, ["search", _ | _], _} -> true
      {:ok, ["api"], args} -> api(args) == {:read, nil}
      {:ok, [g, s | _], _} -> s in Map.get(@read, g, [])
      _ -> false
    end
  end

  @doc "True when the argv is a gh call that publishes to a named repo (see the moduledoc)."
  def write?(argv) do
    case parse(argv) do
      {:ok, ["api"], args} -> match?({:write, _}, api(args))
      {:ok, [g, s | _], args} -> s in Map.get(@write, g, []) and not delete_branch?(g, s, args)
      _ -> false
    end
  end

  defp delete_branch?("pr", "merge", args),
    do: Enum.any?(args, &(&1 == "-d" or String.starts_with?(&1, "--delete-branch")))

  defp delete_branch?(_, _, _), do: false

  @doc "The repo url a gh call names (`https://github.com/O/R`), or nil to use the cwd's `origin`."
  def repo_url(argv) do
    case parse(argv) do
      {:ok, ["api"], args} -> named(args) || api_url(api(args))
      {:ok, _, args} -> named(args)
      _ -> nil
    end
  end

  # `gh <command words> <args>`: `{:ok, leading_non_option_words, args_after_the_command}`; a call with an option
  # before its command, or `--hostname`, is not judged. For `gh api` the args are everything after `api`.
  defp parse([c | rest]) do
    with true <- RemoteCommand.prog_name(c) == "gh",
         false <- Enum.any?(rest, &String.starts_with?(&1, "--hostname")),
         [first | _] <- rest,
         false <- String.starts_with?(first, "-") do
      case rest do
        ["api" | args] ->
          {:ok, ["api"], args}

        _ ->
          {cmd, args} = Enum.split_while(rest, &(not String.starts_with?(&1, "-")))
          {:ok, cmd, args}
      end
    else
      _ -> :error
    end
  end

  defp parse(_), do: :error

  defp named(rest) do
    rest
    |> Enum.chunk_every(2, 1, [nil])
    |> Enum.find_value(fn
      [f, v] when f in ["-R", "--repo"] and is_binary(v) -> repo_of(v)
      ["--repo=" <> v, _] -> repo_of(v)
      _ -> nil
    end)
  end

  defp repo_of(v) do
    case String.split(Creds.strip(v), "/", trim: true) do
      [_, _] -> "https://github.com/" <> v
      [_, _, _] -> "https://" <> v
      _ -> if String.contains?(v, "://"), do: Creds.strip(v)
    end
  end

  defp api_repo(path) do
    case String.split(String.trim_leading(path, "/"), "/") do
      ["repos", o, r | _] -> "https://github.com/#{o}/#{r}"
      _ -> nil
    end
  end

  @api_value_flags ~w(-H --header -q --jq -t --template --cache -p --preview)

  # `{:read, nil}` for a GET, `{:write, repo_url}` for a POST/PATCH/PUT (or any field, which makes gh POST) to
  # repos/O/R/..., `:other` for the rest (DELETE, graphql, a path that names no repo)
  defp api(args) do
    method = method(args)
    path = api_path(args)
    repo = path && api_repo(path)

    fields? =
      Enum.any?(args, fn a -> a in @field_flags or String.starts_with?(a, ["--field=", "--raw-field=", "--input="]) end)

    cond do
      method == "GET" and not fields? -> {:read, nil}
      repo != nil and (method in ["POST", "PATCH", "PUT"] or (method == "GET" and fields?)) -> {:write, repo}
      true -> :other
    end
  end

  defp api_url({:write, repo}), do: repo
  defp api_url(_), do: nil

  defp api_path([f, _ | rest]) when f in @api_value_flags or f in @field_flags or f in ["-X", "--method"],
    do: api_path(rest)

  defp api_path(["-" <> _ | rest]), do: api_path(rest)
  defp api_path([path | _]), do: path
  defp api_path([]), do: nil

  defp method(args) do
    args
    |> Enum.chunk_every(2, 1, [nil])
    |> Enum.find_value("GET", fn
      [f, v] when f in ["-X", "--method"] and is_binary(v) -> String.upcase(v)
      ["-X" <> v, _] when v != "" -> String.upcase(v)
      ["--method=" <> v, _] -> String.upcase(v)
      _ -> nil
    end)
  end
end
