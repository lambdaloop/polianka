#!/bin/sh
# Delete the trees and branches a sweep plan lists (hub_worktree op sweep). The approved delete card runs:
#   sh scripts/sweep-delete.sh <plan.tsv>
# Each plan line is kind, repo, main, path, branch, sha, owner (tab-separated, "-" when none). Every item is re-checked
# when it runs and skipped, with the reason printed, if it changed since the list: a tree must still be at the planned
# commit, clean, merged into main, and its owner line must still name the planned session; a branch must still be at
# the planned commit, merged, and in no worktree. Liveness of the owner is decided when the list is made: this script
# cannot ask the edge whether the session is running.
set -u
plan=${1:?usage: sweep-delete.sh <plan.tsv>}
tab=$(printf '\t')
status=0
while IFS=$tab read -r kind repo main path branch sha owner; do
  [ -n "$kind" ] || continue
  case $kind in
    tree)
      head=$(git -C "$path" rev-parse HEAD 2>/dev/null) || { echo "skip $path: gone"; continue; }
      [ "$head" = "$sha" ] || { echo "skip $path: HEAD moved since the list"; continue; }
      [ -z "$(git -C "$path" status --porcelain 2>/dev/null)" ] || { echo "skip $path: changed since the list"; continue; }
      git -C "$repo" merge-base --is-ancestor "$branch" "$main" 2>/dev/null || { echo "skip $path: $branch is no longer merged into $main"; continue; }
      admin=$(git -C "$path" rev-parse --absolute-git-dir 2>/dev/null)
      now=$(awk '/^session /{print $2}' "$admin/polianka-owner" 2>/dev/null)
      [ "$owner" = "-" ] && owner=""
      [ "$now" = "$owner" ] || { echo "skip $path: owner changed since the list"; continue; }
      git -C "$repo" worktree remove "$path" || { echo "skip $path: git refused to remove it"; status=1; continue; }
      git -C "$repo" update-ref -d "refs/heads/$branch" "$sha" || { echo "removed $path but kept $branch: its ref moved"; status=1; continue; }
      echo "deleted tree $path and branch $branch"
      ;;
    branch)
      now=$(git -C "$repo" rev-parse --verify -q "refs/heads/$branch") || { echo "skip $branch: gone"; continue; }
      [ "$now" = "$sha" ] || { echo "skip $branch: moved since the list"; continue; }
      git -C "$repo" merge-base --is-ancestor "$branch" "$main" 2>/dev/null || { echo "skip $branch: no longer merged into $main"; continue; }
      if git -C "$repo" worktree list --porcelain | grep -qx "branch refs/heads/$branch"; then
        echo "skip $branch: a worktree has it now"
        continue
      fi
      git -C "$repo" update-ref -d "refs/heads/$branch" "$sha" && echo "deleted branch $branch" || status=1
      ;;
    *)
      echo "skip unknown kind $kind"
      ;;
  esac
done < "$plan"
exit $status
