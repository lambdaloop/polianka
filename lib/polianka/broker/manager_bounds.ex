defmodule Polianka.Broker.ManagerBounds do
  @moduledoc """
  Code-enforced bounds for the gated classes the topic manager may approve without a card to Lili:

    * `publish`: a `git push` to the pinned remote `origin`, explicit, with no force, delete, mirror,
      all-refs or `+`/`:` refspec
    * `upload`: no delete, sync, move, mirror or overwrite-by-flag option, and no DELETE method
    * `data_delete`: only paths the broker already holds inside the topic root (validate checks that)

    For every class, a request that names live data (`Config :live_data_dir`) in its cwd, paths or
    absolute argv words stays Lili's card.

  A request outside these bounds is never routed to the manager: it keeps its card. Limitation: an
  upload to an existing remote path (scp, hf, curl PUT) cannot be detected from the argv, so that
  "no overwrite" is not enforced in code for those tools.
  """

  alias Polianka.Broker.GrantArgs

  @classes ~w(publish upload data_delete)
  @pinned_remote "origin"
  @upload_words ~w(rm mv del delete purge deletefile move sync rmdir mirror)

  @doc "The classes the manager may approve inside these bounds."
  def classes, do: @classes

  @doc "`:ok` when the manager may approve the request inside the bounds, else `{:error, why}`."
  def check(%{} = req) do
    cls = to_string(req["class"])
    argv = GrantArgs.unwrap(req["argv"] || [])

    cond do
      cls not in @classes -> {:error, "#{cls} is not a manager class"}
      argv == [] -> {:error, "the request carries no command to check, so it stays Lili's"}
      live_touch?(req) -> {:error, "it names live data, which stays Lili's"}
      cls == "publish" -> publish_check(argv)
      cls == "upload" -> upload_check(argv)
      cls == "data_delete" -> delete_check(req)
    end
  end

  def check(_), do: {:error, "there is no request to check"}

  defp publish_check(argv) do
    case Enum.drop_while(argv, &(&1 != "push")) do
      ["push" | args] -> push_check(args)
      _ -> {:error, "it is not a git push"}
    end
  end

  defp push_check(args) do
    if Enum.any?(args, &push_bad?/1) do
      {:error, "a forced, deleting, mirror or all-refs push stays Lili's"}
    else
      case Enum.reject(args, &String.starts_with?(&1, "-")) do
        [@pinned_remote | refs] ->
          if Enum.any?(refs, &String.starts_with?(&1, ["+", ":"])),
            do: {:error, "a forced or deleting refspec stays Lili's"},
            else: :ok

        [remote | _] ->
          {:error, "a push to #{remote} is not the pinned remote #{@pinned_remote}, so it stays Lili's"}

        [] ->
          {:error, "a push with no remote named stays Lili's (only #{@pinned_remote} is the manager's)"}
      end
    end
  end

  defp push_bad?(w) do
    w in ~w(-f -d --all --mirror) or
      Enum.any?(~w(--force --delete --mirror --all --prune), &String.starts_with?(w, &1))
  end

  defp upload_check(argv) do
    if Enum.any?(argv, &upload_bad?/1),
      do: {:error, "a delete, sync, move, mirror or overwrite upload stays Lili's"},
      else: :ok
  end

  defp upload_bad?(w) do
    String.downcase(w) in @upload_words or
      String.starts_with?(w, "--delete") or
      w in ~w(--del --remove-source-files --mirror --force --overwrite)
  end

  defp delete_check(req) do
    if (req["paths"] || []) == [],
      do: {:error, "a delete with no path stays Lili's"},
      else: :ok
  end

  defp live_touch?(req) do
    dir = Polianka.Config.get(:live_data_dir)
    cwd = req["cwd"] || "/"
    names = [cwd | (req["paths"] || []) ++ (req["argv"] || [])]

    Enum.any?(names, &live?(&1, cwd, dir))
  end

  defp live?(path, cwd, dir) when is_binary(path) and is_binary(dir) and dir != "" do
    p = Path.expand(path, cwd || "/")
    d = Path.expand(dir)
    p == d or String.starts_with?(p, d <> "/")
  end

  defp live?(_, _, _), do: false
end
