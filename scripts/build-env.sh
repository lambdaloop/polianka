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
pe_dirty_report() {
  {
    git -C "$ROOT" --no-optional-locks status --porcelain=v1 --untracked-files=no 2>/dev/null | cut -c4- | sed 's/^/  changed: /'
    git -C "$ROOT" --no-optional-locks ls-files -o --exclude-standard -- lib config rel mix.exs mix.lock native priv 2>/dev/null | sed 's/^/  untracked: /'
  } || true
}
# Prints the offending paths and returns 1 when the checkout is not clean. Nothing is discarded: the changes stay where they are.
pe_refuse_if_dirty() {
  local d
  d=$(pe_dirty_report)
  [ -z "$d" ] && return 0
  echo "refusing: the checkout at $ROOT is not clean (HEAD $(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)). Nothing is built or restarted. Changed:" >&2
  printf '%s\n' "$d" | head -40 >&2
  return 1
}
