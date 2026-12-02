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
    %{
      "id" => "revert",
      "label" => "Revert",
      "consequence" => "save the patch to dev/guards/, then git checkout -- <paths>; delete new files"
    },
    %{
      "id" => "worktree",
      "label" => "Move to a worktree",
      "consequence" => "revert, then apply the patch on a new worktree branch so the trial continues there"
    }
  ]
  def options, do: @options

  @doc "The ask payload fields for an audit card (merge into ask.created with an id/session)."
  def card(paths, suspect_names, patch_rel, suspects \\ []) do
    more = if length(paths) > 3, do: " +#{length(paths) - 3}", else: ""

    %{
      "kind" => "review",
      "takeaway" =>
        String.slice(
          "Tracked code changed outside a session's access: #{Enum.join(Enum.take(paths, 3), ", ")}#{more}",
          0,
          120
        ),
      "body" =>
        "Changed in the main checkout (not authorized): #{Enum.join(paths, ", ")}\nSuspects: #{if suspect_names == [], do: "unknown", else: Enum.join(suspect_names, ", ")}\nPatch saved: #{patch_rel}",
      "options" => @options,
      "blocking" => false,
      "auto_assume" => false,
      "allow_free_text" => true,
      "meanwhile" => "continue with work that doesn't touch these files",
      "irreversible_class" => "tracked_code",
      "audit" => %{"patch" => patch_rel, "paths" => paths, "suspects" => suspects},
      # the asks projection has no "audit" column; the gate column carries the same record so the
      # hub's topic server can still recognize and act on the card (see audit/1)
      "gate" => %{"module" => "audit", "patch" => patch_rel, "paths" => paths, "suspects" => suspects}
    }
  end

  @doc "The audit record of a card (payload `audit`, or the projected `gate` with module audit), or nil."
  def audit(%{"audit" => a}) when is_map(a), do: a
  def audit(%{"gate" => %{"module" => "audit"} = g}), do: g
  def audit(_), do: nil

  @doc """
  Act on Lili's answer in `repo`. Returns `%{"outcome", "deliver"}`; `keep` leaves the checkout
  untouched. `worktree` reverts here; creating the worktree branch is the host's job (the result
  carries `"move" => patch`).
  """
  def on_answer(repo, ask, ans) do
    rec = audit(ask) || %{}
    paths = rec["paths"] || []
    opt = ans["option"]

    cond do
      paths == [] ->
        %{"outcome" => "ignored"}

      ans["actor"] not in ["human", "manager"] ->
        %{"outcome" => "ignored"}

      # the manager may only revert an unauthorized change; keeping it or moving it stays Lili's
      ans["actor"] == "manager" and opt != "revert" ->
        %{"outcome" => "ignored"}

      opt == "keep" ->
        %{
          "outcome" => "kept",
          "deliver" => "Lili said it's fine: the changes to #{Enum.join(paths, ", ")} stay in the checkout."
        }

      opt in ["revert", "worktree"] ->
        case revert(repo, paths, rec["patch"]) do
          :ok -> reverted(rec, paths, opt)
          {:refused, why} -> %{"outcome" => "refused", "deliver" => "Not reverted: #{why}. Nothing was changed."}
          {:error, e} -> %{"outcome" => "refused", "deliver" => "Not reverted: #{inspect(e)}. Nothing was changed."}
        end

      true ->
        %{"outcome" => "ignored"}
    end
  end

  defp reverted(rec, paths, opt) do
    base = %{
      "outcome" => if(opt == "revert", do: "reverted", else: "moved"),
      "deliver" => "Reverted #{Enum.join(paths, ", ")} in the checkout (patch: #{rec["patch"]})."
    }

    if opt == "worktree", do: Map.put(base, "move", rec["patch"]), else: base
  end

  alias Polianka.Worktrees.Git
  @git_ms 15_000

  # Revert the recorded patch, not the paths (audit R10): `git apply -R --check` first, so a file
  # edited again since the card keeps the later change and the card says why. New (untracked) files
  # are not in the patch and are deleted as before. Git calls go through Worktrees.Git (timeout,
  # per-repo serialization).
  defp revert(repo, paths, patch_rel) do
    Git.serial(repo, fn ->
      patch = is_binary(patch_rel) && Path.expand(patch_rel, repo)

      with {:ok, out} <- Git.run(repo, ["ls-files", "-z", "--" | paths], timeout: @git_ms),
           tracked = String.split(out, <<0>>, trim: true),
           :ok <- reverse_patch(repo, tracked, patch) do
        for p <- paths -- tracked, do: File.rm(Path.join(repo, p))
        :ok
      else
        {:refused, _} = r -> r
        {:error, :timeout} -> {:refused, "git timed out"}
        {:error, e} -> {:refused, "git failed (#{inspect(e)})"}
      end
    end)
  end

  defp reverse_patch(_repo, [], _patch), do: :ok
  defp reverse_patch(_repo, _tracked, p) when p in [nil, false], do: {:refused, "no saved patch on the card"}

  defp reverse_patch(repo, _tracked, patch) do
    cond do
      not File.regular?(patch) ->
        {:refused, "the saved patch #{patch} is missing"}

      File.stat!(patch).size == 0 ->
        :ok

      true ->
        case Git.run(repo, ["apply", "-R", "--check", patch], timeout: @git_ms) do
          {:ok, _} ->
            case Git.run(repo, ["apply", "-R", patch], timeout: @git_ms) do
              {:ok, _} -> :ok
              {:error, e} -> {:error, e}
            end

          {:error, :timeout} ->
            {:error, :timeout}

          {:error, _} ->
            {:refused, "files changed since the card"}
        end
    end
  end
end
