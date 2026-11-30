# Sourced by deploy.sh and hot-reload.sh (needs $ROOT). Picks where builds and releases live.
# The build output (mix _build, releases) goes to node-local disk, not the contended NFS: a release build there took 60-200 s,
# because mix reads and writes thousands of small files. Persistent (/nvme1), so a reboot does not lose the running release.
#   PE_BUILD_LOCAL=<dir>  use that dir;  PE_BUILD_LOCAL=off  keep _build and var/releases in the checkout (the old layout)
# Sets PE_LOCAL ("" = old layout), PE_RELEASES (where releases are copied), PE_LOCK (lock file for build/reload runs).
PE_LOCAL="${PE_BUILD_LOCAL-}"
if [ -z "$PE_LOCAL" ] && [ -d "/nvme1/$(id -un)" ] && [ -w "/nvme1/$(id -un)" ]; then PE_LOCAL="/nvme1/$(id -un)/polianka-build/elixir"; fi
if [ "$PE_LOCAL" = off ]; then PE_LOCAL=""; fi
if [ -n "$PE_LOCAL" ]; then
  mkdir -p "$PE_LOCAL/releases"
  PE_RELEASES="$PE_LOCAL/releases"; PE_LOCK="$PE_LOCAL/.deploy.lock"
else
  PE_RELEASES="$ROOT/var/releases"; PE_LOCK="$ROOT/var/.build.lock"
fi
# One build/reload at a time: a second run waits for the running one (parallel mix builds corrupt each other's _build).
# PE_LOCK_HELD=1 (set by hot-reload.sh, which already holds it) skips this.
pe_lock() {
  [ "${PE_LOCK_HELD:-0}" = 1 ] && return 0
  mkdir -p "$(dirname "$PE_LOCK")"; exec 7>"$PE_LOCK"
  flock -w "${PE_LOCK_WAIT:-600}" 7 || { echo "another build/reload is running (waited ${PE_LOCK_WAIT:-600}s)" >&2; return 1; }
  export PE_LOCK_HELD=1
}

# Fingerprint of everything that goes into a release except priv/static (content of the tracked + untracked, not ignored, files).
# deploy.sh stores it in the release (.src-fingerprint); hot-reload.sh takes the asset fast path when the tree still has the
# running release's fingerprint, i.e. only priv/static can differ. Needs $ROOT.
pe_src_fp() {
  (cd "$ROOT" && git ls-files -co --exclude-standard -z -- lib config rel mix.exs mix.lock native priv ':(exclude)priv/static' 2>/dev/null \
    | xargs -0 sha1sum 2>/dev/null | sha1sum | cut -c1-40)
}

# Checkout guard (deploy, hot-reload, restart). A build compiles the checkout as it is and names it by HEAD, so a changed
# tracked file or an untracked source file would ship under a name that is not true. pe_dirty_report prints what is changed
# (nothing when clean) and changes nothing. --no-optional-locks: status never writes the index, so it leaves no index.lock.
# For one dirty path: how long ago it was edited, and the session worktree that holds the same content (its owner).
# Edits belong in a session's own worktree, so a match names who left them; no match means the edit came from outside one.
pe_edit_note() {
  local p=$1 t age w owner="" when
  t=$(stat -c %Y "$ROOT/$p" 2>/dev/null || true)
  if [ -n "$t" ]; then age=$(( ($(date +%s) - t) / 60 )); when="edited ${age} min ago"; else when="deleted"; fi
  for w in "$ROOT"/dev/worktrees/*/; do
    [ -f "$w$p" ] && cmp -s "$w$p" "$ROOT/$p" && { owner=$(basename "$w"); break; }
  done
  if [ -n "$owner" ]; then echo "$when; same content as worktree $owner"; else echo "$when; no worktree holds this content"; fi
}
pe_dirty_report() {
  {
    git -C "$ROOT" --no-optional-locks status --porcelain=v1 --untracked-files=no 2>/dev/null | cut -c4- | while IFS= read -r p; do
      echo "  changed: $p ($(pe_edit_note "$p"))"
    done
    git -C "$ROOT" --no-optional-locks ls-files -o --exclude-standard -- lib config rel mix.exs mix.lock native priv 2>/dev/null | while IFS= read -r p; do
      echo "  untracked: $p ($(pe_edit_note "$p"))"
    done
  } || true
}
# Prints the offending paths and returns 1 when the checkout is not clean. Nothing is discarded: the changes stay where they are.
pe_refuse_if_dirty() {
  local d
  d=$(pe_dirty_report)
  [ -z "$d" ] && return 0
  echo "refusing: the checkout at $ROOT is not clean (HEAD $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)). Nothing is built, restarted or landed. Changed:" >&2
  printf '%s\n' "$d" | head -40 >&2
  echo "Sessions edit in their own worktree, never in this checkout. Move the named edits into the owning worktree (or save them to a patch), then retry. Nothing was discarded." >&2
  return 1
}
# The main branch of this checkout (spec rule 1): git config polianka.main, else origin/HEAD, else main, else master.
# Never the checked-out branch: the release checkout is detached, so HEAD names no branch.
pe_main_branch() {
  local c
  for c in "$(git -C "$ROOT" config --get polianka.main 2>/dev/null || true)" \
    "$(git -C "$ROOT" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true)" main master; do
    [ -n "$c" ] && git -C "$ROOT" rev-parse -q --verify "refs/heads/$c" >/dev/null 2>&1 && { echo "$c"; return 0; }
  done
  return 1
}
# Prints the full sha to build: the argument (a ref or a sha), else the main branch tip. It must be on main (the tip or an
# ancestor of it): a commit that is not landed is refused. Returns 1 with the reason on stderr.
pe_resolve_commit() {
  local ref=${1:-} main sha
  main=$(pe_main_branch) || { echo "refusing: no main branch in $ROOT (set git config polianka.main)" >&2; return 1; }
  [ -n "$ref" ] || ref="refs/heads/$main"
  sha=$(git -C "$ROOT" rev-parse -q --verify "$ref^{commit}" 2>/dev/null) || { echo "refusing: $ref is not a commit in $ROOT" >&2; return 1; }
  if ! git -C "$ROOT" merge-base --is-ancestor "$sha" "refs/heads/$main" 2>/dev/null; then
    echo "refusing: $sha is not on $main, so it is not landed. Land it first (hub_worktree land)." >&2
    return 1
  fi
  echo "$sha"
}
# Detaches the checkout at the sha (no-op when HEAD is already there). Callers run the guard first: nothing is discarded.
pe_detach_at() {
  if [ "$(git -C "$ROOT" rev-parse HEAD 2>/dev/null)" = "$1" ]; then return 0; fi
  git -C "$ROOT" checkout -q --detach "$1" || { echo "refusing: could not check out $1 in $ROOT" >&2; return 1; }
}
# Puts the checkout back on main after a build, when main still contains the built sha and the tree is clean. The build
# itself already used the sha. Otherwise the checkout stays detached at the built sha and the reason goes to stderr.
# Always returns 0, so the caller's exit status never changes.
pe_reattach_main() {
  local built=${1:-} main head
  [ -n "$built" ] || return 0
  main=$(pe_main_branch) || return 0
  head=$(git -C "$ROOT" symbolic-ref -q HEAD 2>/dev/null) || head=""
  if [ "$head" = "refs/heads/$main" ]; then return 0; fi
  if ! git -C "$ROOT" merge-base --is-ancestor "$built" "refs/heads/$main" 2>/dev/null; then
    echo "left detached at $built: $main no longer contains it" >&2
    return 0
  fi
  if [ -n "$(pe_dirty_report)" ]; then
    echo "left detached at $built: the checkout is not clean" >&2
    return 0
  fi
  git -C "$ROOT" switch -q "$main" 2>/dev/null || echo "left detached at $built: could not switch to $main" >&2
  return 0
}
