defmodule Polianka.Edge.Runtime.TaskCard do
  @moduledoc false
  # The task card of a spawned session (`<cwd>/dev/sessions/<name>/task.md`) and the ledger slice it carries.
  # Split out of Launch; Launch keeps delegates.
  alias Polianka.Edge.Runtime.Launch
  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Fs
  alias Polianka.Persist.Raw
  alias Polianka.Root.PromptsRt
  require Logger

  # TS children.ts: the task card lives in <cwd>/dev/sessions/<name>/task.md (<polianka_task>);
  # written once (a relaunch keeps a card Lili may have edited)
  @doc false
  def write_task_md(s, cwd, ledger \\ nil, repo \\ nil) do
    with true <- is_map(s["spawn"]) and s["role"] not in ["manager", "root"] and is_binary(s["name"]),
         folder = Launch.session_folder?(s, repo),
         path = if(folder, do: Path.join(cwd, "task.md"), else: task_md_path(s, cwd)),
         false <- Fs.exists?(path) do
      tree = Launch.tree_session?(s, repo)
      branch = if tree, do: "polianka/wt/#{s["topic"]}/#{Path.basename(cwd)}"
      Fs.mkdir_p!(Path.dirname(path))

      Raw.write!(
        :env,
        path,
        Prompts.task_md(s["name"], s["spawn"],
          role: s["role"],
          cwd: cwd,
          branch: branch,
          repo: repo,
          scratch: if(folder, do: "."),
          ledger: ledger
        )
      )
    end

    :ok
  rescue
    e ->
      Logger.warning("edge runtime: task.md for #{s["id"]}: #{Exception.message(e)}")
      :ok
  end

  # TS children.ts spawn: the task-relevant ledger slice goes in task.md ("" / nil: none)
  @doc false
  def ledger_slice(root, kids, s) when is_pid(root) and is_map(s) do
    with %{} = view <- Polianka.Root.Server.root_view(root, kids),
         t when t != "" <- PromptsRt.slice_for(view, s["id"], get_in(s, ["spawn", "task"])) do
      t
    else
      _ -> nil
    end
  catch
    kind, e ->
      Logger.warning("edge runtime: ledger slice for #{s["id"]}: #{inspect({kind, e})}")
      nil
  end

  def ledger_slice(_, _, _), do: nil

  @doc false
  def task_md_path(s, cwd), do: Path.join([cwd, "dev/sessions", s["name"] || s["id"], "task.md"])
end
