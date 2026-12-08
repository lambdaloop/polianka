defmodule Polianka.Broker.Check do
  @moduledoc """
  Request validation for `Polianka.Broker`: shape, the hard floor, and the command kind read from the argv.

  Resolving paths (realpath per component, on every writable root) can take 10-18 s on a loaded
  NFS, so `check/5` runs in a `Polianka.Tasks` child, outside the broker process and reports back with
  `{:checked, from, session, result}`.
  """
  alias Polianka.Broker.{GrantArgs, Remote}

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

  @doc """
  Validate and normalize a request. `roots` = the session's writable roots (unused by the checks; kept for
  the enrich step). The request's own `class` is ignored: the kind is read from the argv (`kind/2`), so a
  session never has to pick one.
  """
  def validate(req, _roots) do
    req = string_keys(req)
    paths = req["paths"] || []
    raw = GrantArgs.unwrap(req["argv"])
    class = kind(raw, paths)
    cwd = req["cwd"] || delete_cwd(class, paths)
    paths = if class == "data_delete" and paths == [], do: rm_targets(raw, cwd), else: paths
    argv = delete_argv(raw, class, paths)

    case shape_problem(argv, cwd, paths) || floor_problem(req, argv, cwd, paths) ||
           class_problem(class, argv, cwd, paths) || Polianka.Broker.ShellRun.detached(argv, cwd) do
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

  @upload_progs ~w(scp rsync rclone)

  @doc """
  The kind of a host command, read from its argv (and `paths`): `data_delete` (an `rm`, or no argv with
  paths), `publish` (`git push`, `gh`), `upload` (an `hf upload`, a cloud copy, or an scp/rsync/rclone whose
  last argument is remote), else `jobs`. The kind only picks the safeguards: delete preview and audit,
  push backup refs, upload dry run.
  """
  def kind(argv, paths) when argv in [nil, []], do: if(paths != [], do: "data_delete", else: "jobs")

  def kind([cmd | rest], _paths) when is_binary(cmd) do
    prog = Path.basename(cmd)
    last = rest |> Enum.reject(&String.starts_with?(&1, "-")) |> List.last()

    cond do
      prog in ["rm", "unlink"] -> "data_delete"
      prog == "gh" or (prog == "git" and GrantArgs.git_push?(["git" | rest])) -> "publish"
      upload?(prog, rest, last) -> "upload"
      true -> "jobs"
    end
  end

  def kind(_argv, _paths), do: "jobs"

  defp upload?(prog, [sub | _], _last) when prog in ["hf", "huggingface-cli"],
    do: sub in ["upload", "upload-large-folder"]

  defp upload?(prog, _rest, last) when prog in @upload_progs and is_binary(last),
    do: Remote.upload_dest([prog, last]) != nil

  defp upload?(prog, _rest, last) when prog in ["aws", "gsutil"] and is_binary(last), do: String.contains?(last, "://")
  defp upload?(_prog, _rest, _last), do: false

  # a delete needs no working directory: the parent of its first path stands in for it
  defp delete_cwd("data_delete", [p | _]) when is_binary(p), do: Path.dirname(p)
  defp delete_cwd(_, _), do: nil

  # a delete is its paths: the broker removes them itself, so the argv is only the record of it
  defp delete_argv(argv, "data_delete", [_ | _] = paths) when argv in [nil, []] and is_list(paths),
    do: ["rm", "-rf", "--" | Enum.filter(paths, &is_binary/1)]

  defp delete_argv(argv, _class, _paths), do: argv

  # an `rm` sent without `paths`: its targets are the paths (resolved on the cwd)
  defp rm_targets([_ | args], cwd) when is_binary(cwd) do
    {_, targets} =
      Enum.reduce(args, {false, []}, fn
        "--", {false, acc} -> {true, acc}
        "-" <> _, {false, acc} -> {false, acc}
        a, {d, acc} -> {d, [Path.expand(a, cwd) | acc]}
      end)

    Enum.reverse(targets)
  end

  defp rm_targets(_argv, _cwd), do: []

  # the hard floor is the one bound: a request naming it is refused here, with the reason, and no card is made
  defp floor_problem(req, argv, cwd, paths) do
    case Polianka.Broker.Floor.check(%{"argv" => argv, "cwd" => cwd, "paths" => paths, "topic" => req["topic"]}) do
      :ok -> nil
      {:floor, reason} -> reason
    end
  end

  defp shape_problem(argv, cwd, paths) do
    cond do
      not (is_list(argv) and argv != [] and Enum.all?(argv, &(is_binary(&1) and &1 != ""))) ->
        "argv must be a non-empty list of strings (no shell)"

      not (is_binary(cwd) and abs?(cwd)) ->
        "cwd must be an absolute path"

      not (is_list(paths) and Enum.all?(paths, &(is_binary(&1) and abs?(&1)))) ->
        "paths must be absolute"

      true ->
        nil
    end
  end

  # a delete's card previews exactly `paths`: an rm target outside them would go unseen
  defp class_problem("data_delete", _argv, _cwd, []), do: "a delete needs the paths it deletes"

  defp class_problem("data_delete", argv, cwd, paths) do
    cond do
      Enum.member?(paths, "/") -> "a delete of / is refused"
      (out = outside_targets(argv, cwd, paths)) != [] -> "rm targets outside paths: #{Enum.join(out, ", ")}"
      true -> nil
    end
  end

  defp class_problem(_class, _argv, _cwd, _paths), do: nil

  defp real(p),
    do:
      (case Polianka.PathSafe.realpath_loose(Path.expand(p)) do
         {:ok, r} -> r
         :error -> "/nonexistent/\0"
       end)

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
