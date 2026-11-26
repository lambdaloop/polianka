defmodule Polianka.Tools.Hub.Starts do
  @moduledoc """
  Which hub_spawn starts need Lili's Start card (TS access/bounds.ts `routineAccess`, accessrt.ts
  `startsWithoutCard`, access/index.ts `widening`/`within`). Pure.

  * `within?(child, parent)`: the child adds nothing over its parent's access (G23: starts at once).
  * `routine(acc, mode, role, root, opts)`: the mode template plus the task's own narrow paths
    (G22: topic setting `auto_approve_starts`, default on; `routine_roots` from `.pi/hub.json`).
  * `without_card(acc, mode, role, parent_access, o)` -> `{:ok, via} | {:card, reasons}`.
  """
  alias Polianka.Root.Access

  @dev_ok [~r{^dev/specs/}, ~r{^dev/worktrees/}, ~r{^dev/sessions/[^/]+/}]
  @git_top ~r{^\.git(/|$)}
  @protected [~r{^\.git(/|$)}, ~r{(^|/)\.git(/|$)}, ~r{^\.pi(/|$)}, ~r{^\.agents(/|$)}, ~r{(^|/)node_modules(/|$)}]
  @work_product ~r{(^|/)(scratch)(/|$)|(^|/)dev/(reports|sessions)(/|$)}
  @shared_tmp ~r{^/(var/)?tmp(/|$)}
  @glob ~r/[*?\[{]/

  @doc "Start without a card? `o`: %{auto_approve: bool, root: folder, extra_roots: [abs], mounts: [abs], autostart: bool}"
  def without_card(acc, mode, role, parent_access, o \\ %{}) do
    cond do
      o[:autostart] == true ->
        {:ok, "test_autostart"}

      is_map(parent_access) and parent_within?(acc, parent_access, o) ->
        {:ok, "within_parent"}

      o[:auto_approve] == false ->
        {:card, ["auto-approve is off for this topic"]}

      rooted_start?(acc, mode, role, o) ->
        {:ok, "project_root"}

      true ->
        case routine(acc, mode, role, o[:root] || "/", o) do
          {true, _} -> {:ok, "auto_approve_start"}
          {false, rs} -> {:card, rs}
        end
    end
  end

  @doc """
  A start whose writes all lie inside the topic's approved project roots (or its worktree dirs;
  a root's `.git` only with commit) and that adds no data areas, jobs, or network beyond its mode
  template (unless the task asks for network) starts without a card. `o[:project_roots]`: the roots.
  """
  def rooted_start?(acc, mode, role, o) do
    roots = o[:project_roots] || []
    tpl = Access.template_for(mode || "research", role)
    writes = acc["write"] || []
    base = o[:root]

    (roots != [] or writes != []) and is_list(writes) and
      match?(
        {:ok, _},
        Polianka.ProjectRoots.routine_access(Map.delete(acc, "network"), roots, base, commit: acc["commit"] == true)
      ) and
      (rank(acc["network"]) <= rank(tpl["network"]) or o[:task_wants_network] == true) and
      not (acc["jobs"] == true and tpl["jobs"] != true)
  end

  @doc "What `next` adds over `prev` (TS widening); `any` false = within."
  def widening(prev, next) do
    p = prev || Access.template_for("research", nil)

    w = %{
      "write" => Enum.reject(next["write"] || [], &glob_covered?(&1, p["write"] || [])),
      "data_write" => Enum.reject(next["data_write"] || [], &glob_covered?(&1, p["data_write"] || [])),
      "commit" => next["commit"] == true and p["commit"] != true,
      "network" => rank(next["network"]) > rank(p["network"]),
      "jobs" => next["jobs"] == true and p["jobs"] != true,
      "job_hosts" => Enum.reject(next["job_hosts"] || [], &(&1 in (p["job_hosts"] || [])))
    }

    any = w["write"] != [] or w["data_write"] != [] or w["commit"] or w["network"] or w["jobs"] or w["job_hosts"] != []
    Map.put(w, "any", any)
  end

  def within?(child, parent), do: not widening(parent, child)["any"]

  @doc """
  The parent's access for `without_card/5`: its published record (`Polianka.Access.of_row/2`)
  when its daemon announced one, else its declared `access` (old rows, sandbox off).
  """
  def parent_access(nil), do: nil

  def parent_access(row) do
    case Polianka.Access.of_row(row) do
      %{"source" => "declared"} -> row["access"]
      r -> r
    end
  end

  # a parent with a published access record (`Polianka.Access`): what the child will get
  # (`Access.for_spawn/3` over the topic root) against what the parent's sandbox really has
  defp parent_within?(acc, parent, o) do
    if Polianka.Access.record?(parent),
      do: Polianka.Access.within?(Polianka.Access.for_spawn(acc, o[:root] || parent["root"] || "/"), parent),
      else: within?(acc, parent)
  end

  defp rank(n), do: Polianka.Access.Policy.rank(n, 2)

  def glob_covered?(p, roots) do
    # F41: an entry with ".." is covered only after lexical normalization; one that climbs
    # out of the root is never covered (and routine/5 then refuses it)
    case if Polianka.PathSafe.dotdot?(p), do: Polianka.Tools.Hub.SpawnPlan.norm_path(p), else: {:ok, p} do
      {:ok, n} -> covered?(n, roots)
      :error -> false
    end
  end

  defp covered?(p, roots) do
    stat = fn g ->
      case Regex.run(@glob, g, return: :index) do
        nil -> g
        [{i, _}] -> g |> binary_part(0, i) |> String.replace(~r{/[^/]*$}, "")
      end
    end

    Enum.any?(roots, fn r ->
      cond do
        r == p or r == "**" ->
          r == p or not String.starts_with?(p, "/")

        Regex.match?(@glob, r) ->
          String.ends_with?(r, "/**") and
            (fn pre, ps -> ps == pre or String.starts_with?(ps, pre <> "/") end).(String.slice(r, 0..-4//1), stat.(p))

        true ->
          (ps = stat.(p)) == r or String.starts_with?(ps, r <> "/")
      end
    end)
  end

  @doc "hub.json routine_roots → usable absolute folders (≥ 3 levels, no `..`, no globs; never home or a mount)."
  def routine_roots(raw, home, mounts \\ [])

  def routine_roots(raw, home, mounts) when is_list(raw) do
    home = home && String.trim_trailing(home, "/")

    raw
    |> Enum.map(&(to_string(&1 || "") |> String.trim() |> String.trim_trailing("/")))
    |> Enum.filter(fn p ->
      String.starts_with?(p, "/") and not String.contains?(p, "..") and not Regex.match?(~r/[*?\[{$~]/, p) and
        length(String.split(p, "/", trim: true)) >= 3 and p != home and p not in mounts
    end)
    |> Enum.uniq()
  end

  def routine_roots(_, _, _), do: []

  defp glob_prefix(g) do
    case Regex.run(@glob, g, return: :index) do
      nil ->
        g

      [{i, _}] ->
        case :binary.matches(binary_part(g, 0, i), "/") |> List.last() do
          {j, _} when j > 0 -> binary_part(g, 0, j)
          _ -> "/"
        end
    end
  end

  defp write_problem(g, root, extra, commit \\ false) do
    r = String.trim_trailing(root, "/")

    cond do
      g in ["", "**", "*", "/", "."] ->
        "write \"#{g}\" is the whole checkout"

      String.contains?(g, "..") ->
        "write #{g}: no .."

      String.starts_with?(g, "/") and Regex.match?(@shared_tmp, g) ->
        nil

      String.starts_with?(g, "/") and Enum.any?(extra, &(g == &1 or String.starts_with?(g, &1 <> "/"))) ->
        if Regex.match?(~r{(^|/)\.git(/|$)}, g), do: "write #{g}: protected (git internals)"

      String.starts_with?(g, "/") and g != r and not String.starts_with?(g, r <> "/") ->
        "write #{g} is outside the topic root"

      String.starts_with?(g, "/") and g == r ->
        "write #{g} is the whole checkout"

      true ->
        rel_problem(g, if(String.starts_with?(g, "/"), do: String.replace_prefix(g, r <> "/", ""), else: g), commit)
    end
  end

  defp rel_problem(g, rel, commit) do
    pre = rel |> glob_prefix() |> String.trim_trailing("/")

    cond do
      # with commit, the checkout's own .git is part of committing (rule: commits need no ask)
      commit and Regex.match?(@git_top, rel) ->
        nil

      String.starts_with?(g, "~") or String.starts_with?(g, "$") ->
        "write #{g}: no ~ or variables"

      pre == "" and Regex.match?(@glob, rel) ->
        "write #{g}: a glob with no directory prefix covers the whole checkout"

      Enum.any?(@protected, &Regex.match?(&1, rel)) ->
        "write #{g}: protected (git internals, runtime state, config, dependencies)"

      Regex.match?(~r{^dev(/|$)}, rel) and
          not Enum.any?(@dev_ok, &Regex.match?(&1, if(String.ends_with?(rel, "/"), do: rel, else: rel <> "/"))) ->
        "write #{g}: dev/ is polianka's state (only specs, worktrees and session folders)"

      true ->
        nil
    end
  end

  defp data_problem(p, mounts) do
    s =
      case String.trim_trailing(p, "/"),
        do: (
          "" -> "/"
          x -> x
        )

    pre =
      case s |> glob_prefix() |> String.trim_trailing("/"),
        do: (
          "" -> "/"
          x -> x
        )

    cond do
      not String.starts_with?(pre, "/") -> "data path #{p} must be absolute"
      pre == "/" or pre in mounts or length(String.split(pre, "/", trim: true)) < 2 -> "data path #{p} is too broad"
      true -> nil
    end
  end

  defp data_outside(p, root, extra) do
    r = String.trim_trailing(root, "/")

    if Enum.any?([r | extra], &(p == &1 or String.starts_with?(p, &1 <> "/"))),
      do: nil,
      else: "data path #{p} is outside the topic root"
  end

  defp work_product?(g, root) do
    r = String.trim_trailing(root, "/")
    rel = if String.starts_with?(g, r <> "/"), do: String.replace_prefix(g, r <> "/", ""), else: g
    Regex.match?(@work_product, rel) and not String.contains?(g, "..")
  end

  @doc "routineAccess: `{ok?, reasons}`. `o`: extra_roots, mounts, task_wants_network."
  # split into per-rule checks in step 16 (module split)
  # credo:disable-for-next-line
  def routine(acc, mode, role, root, o \\ %{}) do
    mode = mode || "research"
    tpl = Access.template_for(mode, role)
    extra = o[:extra_roots] || []
    writes = acc["write"] || []
    rs = write_reasons(acc, mode, role, root, extra)

    may_write = mode != "research" and role != "reviewer"
    jobs_ok = o[:jobs_ok] == true and role != "reviewer"
    hosts = acc["job_hosts"] || []

    rs =
      rs ++
        if(tpl["commit"] != true and acc["commit"] == true and not (may_write and writes != []),
          do: ["commits are not in this mode's template"],
          else: []
        ) ++
        if(tpl["jobs"] != true and not jobs_ok and acc["jobs"] == true and (role == "reviewer" or hosts != []),
          do: ["cluster jobs are not in this mode's template"],
          else: []
        ) ++
        if(hosts != [] and tpl["jobs"] != true and not jobs_ok, do: ["job hosts without jobs"], else: []) ++
        data_reasons(acc, mode, root, extra, o) ++
        network_reasons(acc, mode, tpl, o)

    {rs == [], rs}
  end

  defp write_reasons(acc, mode, role, root, extra) do
    writes = acc["write"] || []
    in_extra = fn g -> Enum.any?(extra, &(g == &1 or String.starts_with?(g, &1 <> "/"))) end

    cond do
      role == "reviewer" ->
        if writes != [], do: ["a reviewer is read-only by template; it asks for writes (#{hd(writes)})"], else: []

      mode == "research" ->
        Enum.flat_map(writes, fn g ->
          if work_product?(g, root) or in_extra.(g),
            do: List.wrap(write_problem(g, root, extra)),
            else: ["research is read-only by template; it asks for writes (#{g})"]
        end)

      true ->
        Enum.flat_map(writes, &List.wrap(write_problem(&1, root, extra, acc["commit"] == true)))
    end
  end

  defp data_reasons(acc, mode, root, extra, o) do
    dw = acc["data_write"] || []
    mounts = o[:mounts] || []

    if mode != "ops" and dw != [] do
      ["data writes are an ops template feature"]
    else
      Enum.flat_map(
        dw,
        &List.wrap(
          data_problem(&1, mounts) || if(o[:data_outside_root_ok], do: nil, else: data_outside(&1, root, extra))
        )
      )
    end
  end

  defp network_reasons(acc, mode, tpl, o) do
    if rank(acc["network"]) > rank(tpl["network"]) and o[:task_wants_network] != true,
      do: [
        "network: #{acc["network"]} is wider than the #{mode} template (#{tpl["network"]}) and the task doesn't say it needs it"
      ],
      else: []
  end
end
