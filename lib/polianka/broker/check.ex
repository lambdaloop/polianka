defmodule Polianka.Broker.Check do
  @moduledoc """
  Request validation for `Polianka.Broker`: shape, class and path confinement on resolved paths.

  Resolving paths (realpath per component, on every writable root) can take 10-18 s on a loaded
  NFS, so `check/5` runs in a `Polianka.Tasks` child, outside the broker process and reports back with
  `{:checked, from, session, result}`.
  """
  @classes ~w(publish data_delete jobs upload)

  @doc false
  # Runs in a task of its own (started as an MFA, so no closure pins old code across hot loads).
  def check(broker, from, roots, session, req) do
    res =
      try do
        roots = Enum.map(if(is_function(roots, 1), do: roots.(session), else: roots), &Path.expand/1)

        with {:ok, r} <- validate(req, roots), do: Polianka.Broker.Enrich.run(r, session, roots, broker: broker)
      rescue
        e -> {:error, "request check failed: " <> Exception.message(e)}
      catch
        kind, err -> {:error, "request check failed: #{inspect({kind, err}, limit: 5)}"}
      end

    send(broker, {:checked, from, session, res})
  end

  @doc "Validate and normalize a request. `roots` = the session's writable roots."
  def validate(req, roots) do
    req = string_keys(req)
    class = to_string(req["class"] || "")
    paths = req["paths"] || []
    cwd = req["cwd"] || delete_cwd(class, paths)
    argv = Polianka.Broker.GrantArgs.unwrap(delete_argv(req["argv"], class, paths))

    case problem(argv, cwd, class, paths, roots, req) do
      nil ->
        {:ok,
         %{
           "argv" => argv,
           "cwd" => real(cwd),
           "class" => class,
           "paths" => Enum.map(paths, &real_parent/1),
           "reason" => to_string(req["reason"] || ""),
           "topic" => req["topic"]
         }}

      msg ->
        {:error, msg}
    end
  end

  # checked in this order; the first problem found is the answer
  defp problem(argv, cwd, class, paths, roots, req),
    do:
      shape_problem(argv, cwd, class) || path_problem(class, paths, roots) || floor_problem(req, argv, cwd, paths) ||
        class_problem(argv, cwd, class, paths)

  # a delete needs no working directory: the parent of its first path stands in for it
  defp delete_cwd("data_delete", [p | _]) when is_binary(p), do: Path.dirname(p)
  defp delete_cwd(_, _), do: nil

  # a delete is its paths: the broker removes them itself, so the argv is only the record of it
  defp delete_argv(argv, "data_delete", [_ | _] = paths) when argv in [nil, []] and is_list(paths),
    do: ["rm", "-rf", "--" | Enum.filter(paths, &is_binary/1)]

  defp delete_argv(argv, _class, _paths), do: argv

  # the hard floor is the one bound: a request naming it is refused here, with the reason, and no card is made
  defp floor_problem(req, argv, cwd, paths) do
    case Polianka.Broker.Floor.check(%{"argv" => argv, "cwd" => cwd, "paths" => paths, "topic" => req["topic"]}) do
      :ok -> nil
      {:floor, reason} -> reason
    end
  end

  defp shape_problem(argv, cwd, class) do
    cond do
      not (is_list(argv) and argv != [] and Enum.all?(argv, &(is_binary(&1) and &1 != ""))) ->
        "argv must be a non-empty list of strings (no shell)"

      class not in @classes ->
        "class must be one of #{Enum.join(@classes, ", ")}"

      not (is_binary(cwd) and abs?(cwd)) ->
        "cwd must be an absolute path"

      true ->
        nil
    end
  end

  defp path_problem(class, paths, roots) do
    cond do
      not (is_list(paths) and Enum.all?(paths, &(is_binary(&1) and abs?(&1)))) ->
        "paths must be absolute"

      # B2: paths are bound writable, so outside data_delete they must sit in the writable roots
      class != "data_delete" and outside_paths(paths, roots) != [] ->
        "paths outside the session's writable roots: #{Enum.join(outside_paths(paths, roots), ", ")}"

      true ->
        nil
    end
  end

  defp class_problem(argv, _cwd, "upload", _paths) do
    if Polianka.Broker.Remote.upload_dest(argv) == nil,
      do: "upload needs a remote destination in argv (host:path, user@host:path or an http(s)/s3/gs/hf url)"
  end

  defp class_problem(argv, cwd, "data_delete", paths) do
    cond do
      paths == [] ->
        "data_delete needs the paths it deletes"

      outside_targets(argv, cwd, paths) != [] ->
        "rm targets outside paths: #{Enum.join(outside_targets(argv, cwd, paths), ", ")}"

      true ->
        nil
    end
  end

  defp class_problem(_argv, _cwd, _class, _paths), do: nil

  defp real(p),
    do:
      (case Polianka.PathSafe.realpath_loose(Path.expand(p)) do
         {:ok, r} -> r
         :error -> "/nonexistent/\0"
       end)

  defp outside_paths(paths, roots),
    do: Enum.reject(paths, fn p -> Enum.any?(real_roots(roots), &inside?(real(p), &1)) end)

  defp real_roots(roots), do: Enum.map(roots, &real/1)
  # data_delete removes the link itself, not its target: resolve the parent, keep the last component
  defp real_parent(p),
    do:
      (
        p = Path.expand(p)
        if(p == "/", do: "/", else: Path.join(real(Path.dirname(p)), Path.basename(p)))
      )

  @doc "rm targets (non-flag args; everything after `--`) that are not inside one of `paths`."
  def outside_targets([cmd | args], cwd, paths) do
    if Path.basename(cmd) == "rm" do
      {_, targets} =
        Enum.reduce(args, {false, []}, fn
          "--", {false, acc} -> {true, acc}
          "-" <> _, {false, acc} -> {false, acc}
          a, {d, acc} -> {d, [a | acc]}
        end)

      targets
      |> Enum.reverse()
      |> Enum.reject(fn t -> Enum.any?(paths, &inside?(Path.expand(t, cwd), Path.expand(&1))) end)
    else
      []
    end
  end

  # requests arrive atom-keyed (Glue) or string-keyed (frames, tests): read one shape
  defp string_keys(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp abs?(p), do: Path.type(p) == :absolute

  @doc "Is `p` the same as or below `root` (both expanded, not resolved)?"
  def inside?(p, root),
    do:
      (
        p = Path.expand(p)
        root = Path.expand(root)
        p == root or String.starts_with?(p, String.trim_trailing(root, "/") <> "/")
      )
end
