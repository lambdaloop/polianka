defmodule Polianka.Root.Audit do
  @moduledoc """
  The tracked-code audit card (TS guardrt.ts audit/onAuditAnswer, de84f90): tracked files changed
  in the checkout outside any session's access. Lili picks "It's fine" (`keep`: nothing is
  reverted), `revert` (git checkout / delete new files; the patch stays in dev/guards/) or
  `worktree` (revert, then re-apply the patch on a new worktree branch). Pure card shape plus the
  answer action; the turn-end diff that opens the card runs on the host.
  """

  @options [
    %{"id" => "keep", "label" => "It's fine", "consequence" => "keep the changes in the checkout; nothing is reverted"},
    %{"id" => "revert", "label" => "Revert", "consequence" => "save the patch to dev/guards/, then git checkout -- <paths>; delete new files"},
    %{"id" => "worktree", "label" => "Move to a worktree", "consequence" => "revert, then apply the patch on a new worktree branch so the trial continues there"}
  ]
  def options, do: @options

  @doc "The ask payload fields for an audit card (merge into ask.created with an id/session)."
  def card(paths, suspect_names, patch_rel, suspects \\ []) do
    more = if length(paths) > 3, do: " +#{length(paths) - 3}", else: ""

    %{
      "kind" => "review",
      "takeaway" => String.slice("Tracked code changed outside a session's access: #{Enum.join(Enum.take(paths, 3), ", ")}#{more}", 0, 120),
      "body" => "Changed in the main checkout (not authorized): #{Enum.join(paths, ", ")}\nSuspects: #{if suspect_names == [], do: "unknown", else: Enum.join(suspect_names, ", ")}\nPatch saved: #{patch_rel}",
      "options" => @options,
      "blocking" => false,
      "auto_assume" => false,
      "allow_free_text" => true,
      "meanwhile" => "continue with work that doesn't touch these files",
      "irreversible_class" => "tracked_code",
      "audit" => %{"patch" => patch_rel, "paths" => paths, "suspects" => suspects}
    }
  end

  @doc """
  Act on Lili's answer in `repo`. Returns `%{"outcome", "deliver"}`; `keep` leaves the checkout
  untouched. `worktree` reverts here; creating the worktree branch is the host's job (the result
  carries `"move" => patch`).
  """
  def on_answer(repo, ask, ans) do
    paths = get_in(ask, ["audit", "paths"]) || []
    opt = ans["option"]

    cond do
      paths == [] -> %{"outcome" => "ignored"}
      ans["actor"] not in [nil, "human"] -> %{"outcome" => "ignored"}
      opt == "keep" -> %{"outcome" => "kept", "deliver" => "Lili said it's fine: the changes to #{Enum.join(paths, ", ")} stay in the checkout."}
      opt in ["revert", "worktree"] ->
        revert(repo, paths)
        base = %{"outcome" => if(opt == "revert", do: "reverted", else: "moved"),
                 "deliver" => "Reverted #{Enum.join(paths, ", ")} in the checkout (patch: #{get_in(ask, ["audit", "patch"])})."}
        if opt == "worktree", do: Map.put(base, "move", get_in(ask, ["audit", "patch"])), else: base
      true -> %{"outcome" => "ignored"}
    end
  end

  defp revert(repo, paths) do
    {out, _} = System.cmd("git", ["-C", repo, "ls-files", "-z", "--" | paths], stderr_to_stdout: true)
    tracked = out |> String.split(<<0>>, trim: true)
    if tracked != [], do: System.cmd("git", ["-C", repo, "checkout", "--" | tracked], stderr_to_stdout: true)
    for p <- paths -- tracked, do: File.rm(Path.join(repo, p))
    :ok
  end
end
