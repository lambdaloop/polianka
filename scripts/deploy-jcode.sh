#!/usr/bin/env bash
# Deploy a landed jcode commit for Polianka's jcode sessions: build the jcode checkout at <repo> (selfdev profile), install
# it as ~/.jcode/builds/versions/<head9>/jcode and atomically repoint ~/.jcode/builds/current/jcode (what `jcode` on PATH
# runs). Session hosts are restarted afterwards by the action (restart_hosts: "jcode") and launch the new binary.
#   deploy-jcode.sh <repo> <sha>      the checkout must contain <sha> (land it first)
#   deploy-jcode.sh <repo> --current  print the installed current version
# After the repoint the new build must answer `--version`. If it does not, current goes back to the previous build (checked the
# same way), the verdict goes to $POLIANKA_ACTION_RESULT when that is set, and the script exits 1.
set -euo pipefail
REPO="$(cd "${1:?repo}" && pwd)"; cd "$REPO"
B="${JCODE_BUILDS_DIR:-$HOME/.jcode/builds}"
if [ "${2:-}" = "--current" ]; then cat "$B/current-version"; exit 0; fi
SHA="$(git rev-parse --verify --quiet "${2:?sha}^{commit}")" || { echo "unknown sha: $2" >&2; exit 1; }
git merge-base --is-ancestor "$SHA" HEAD || { echo "$SHA is not in the checked-out branch (land it first)" >&2; exit 1; }
H="$(git rev-parse --short=9 HEAD)"
# <repo> is the jcode workspace, polianka-elixir/jcode (it may be a subdirectory of the git repo: status, history and the version
# count look only at that directory, so Elixir edits never block a jcode deploy; HEAD is still the repo's).
# Refuses (exit 5, nothing built or installed) when the checkout has changed tracked files or untracked source files: the build
# is named by HEAD, so it must be exactly what HEAD says. Checked before the build and again before install: a change made during
# the build would otherwise ship under HEAD's name. --no-optional-locks: the check never writes the index.
jcode_dirty() {
  { git --no-optional-locks status --porcelain=v1 --untracked-files=no -- . | cut -c4- | sed 's/^/  changed: /'
    git --no-optional-locks ls-files -o --exclude-standard -- crates src vendor elixir protocol Cargo.toml Cargo.lock build.rs | sed 's/^/  untracked: /'
  } || true
}
jcode_refuse_if_dirty() {
  local d
  d=$(jcode_dirty)
  [ -z "$d" ] && return 0
  echo "refusing: the jcode checkout at $REPO is not clean (HEAD $H). Nothing is built or installed. Changed:" >&2
  printf '%s\n' "$d" | head -40 >&2
  exit 5
}
# Build on node-local disk (cargo's target/ on the contended NFS made a build 88-179 s); POLIANKA_LOCAL_BASE=off keeps target/ in the repo.
# One build at a time: a second deploy waits for the running one instead of both fighting over target/.
LB="${POLIANKA_LOCAL_BASE-}"
if [ -z "$LB" ] && [ -d "/nvme1/$(id -un)" ] && [ -w "/nvme1/$(id -un)" ]; then LB="/nvme1/$(id -un)/polianka-build"; fi
[ "$LB" = off ] && LB=""
if [ -n "$LB" ] && [ -z "${CARGO_TARGET_DIR:-}" ]; then mkdir -p "$LB" && export CARGO_TARGET_DIR="$LB/jcode-target"; fi
BUILT="${JCODE_BUILT_BIN:-${CARGO_TARGET_DIR:-target}/selfdev/jcode}"
mkdir -p "$B"; exec 9>"$B/.deploy.lock"
flock -w "${POLIANKA_DEPLOY_LOCK_WAIT:-600}" 9 || { echo "another jcode deploy is running" >&2; exit 1; }
jcode_refuse_if_dirty
if [ ! -x "$B/versions/$H/jcode" ]; then
  # Build with a FIXED identity placeholder (hash "sidecar"): cargo's build-meta input never changes, so a deploy only recompiles
  # crates whose code changed, not jcode-build-meta and everything above it (was ~25 s for a commit-only change). The real identity
  # is installed next to the binary as jcode.identity / jcode.changelog, which jcode-build-meta reads at startup.
  # A source newer than the build start means cargo may have compiled the old text: on NFS a just-landed file can show up (new
  # mtime and content) seconds after the merge, so ecd6bb3e shipped without its fix. Rebuild until no source is newer (max 3).
  for try in 1 2 3; do
    MARK="$(mktemp "${TMPDIR:-/tmp}/jcode-build-start.XXXXXX")"
    JCODE_BUILD_GIT_HASH=sidecar JCODE_BUILD_GIT_DATE=unknown JCODE_BUILD_GIT_DIRTY=0 JCODE_BUILD_GIT_TAG= JCODE_BUILD_CHANGELOG_RAW= \
      ${JCODE_BUILD_CMD:-scripts/dev_cargo.sh build --profile selfdev -p jcode --bin jcode}
    NEWER="$(find crates src vendor Cargo.toml Cargo.lock build.rs -newer "$MARK" -type f \( -name '*.rs' -o -name '*.toml' -o -name Cargo.lock \) 2>/dev/null | head -5 || true)"
    rm -f "$MARK"
    [ -z "$NEWER" ] && break
    [ "$try" = 3 ] && { echo "refusing: sources kept changing during the build:" >&2; echo "$NEWER" >&2; exit 5; }
    echo "sources changed during the build, rebuilding:" >&2; echo "$NEWER" >&2
  done
  jcode_refuse_if_dirty
  mkdir -p "$B/versions/$H"
  # Same version math as crates/jcode-build-meta/build.rs: base semver from Cargo.toml + commits since tag v<base>.
  BASE="$(awk '/^\[/{p=($0=="[package]")} p && /^version[ ]*=/{gsub(/[" ]/,"",$0); sub(/^version=/,"",$0); print; exit}' Cargo.toml 2>/dev/null || true)"; [ -n "$BASE" ] || BASE=0.0.0
  OFFSET="$(git rev-list --count "v$BASE..HEAD" -- . 2>/dev/null || echo 0)"
  SEMVER="${BASE%.*}.$(( ${BASE##*.} + OFFSET ))"
  {
    printf 'version=v%s-dev (%s)\nsemver=%s\ngit_hash=%s\n' "$SEMVER" "$H" "$SEMVER" "$H"
    printf 'git_date=%s\ngit_tag=%s\n' "$(git log -1 --format=%ci)" "$(git describe --tags --always 2>/dev/null || true)"
  } > "$B/versions/$H/jcode.identity.new"
  git log -700 '--format=%h|%ct|%D|%s' -- . > "$B/versions/$H/jcode.changelog.new"
  install -m 755 "$BUILT" "$B/versions/$H/jcode.new"
  mv -T "$B/versions/$H/jcode.identity.new" "$B/versions/$H/jcode.identity"
  mv -T "$B/versions/$H/jcode.changelog.new" "$B/versions/$H/jcode.changelog"
  mv -T "$B/versions/$H/jcode.new" "$B/versions/$H/jcode"
fi
# The jcode Elixir supervisor (elixir/jcode_supervisor): a mix release with bundled ERTS, installed next to the binary as
# versions/<H>/jcode-supervisor/ (jcode finds it there and starts the server under it). Installed by default (Lili,
# 2026-12-02). Rollbacks: JCODE_NO_SUPERVISOR=1 at run time (no redeploy), or JCODE_SUPERVISOR_INSTALL=0 here, which installs
# no supervisor and removes one left in versions/<H>, so jcode runs plain (plain jcode keeps background tasks and reload).
# See jcode/docs/SUPERVISOR_RECOVERY.md. To try a deploy without touching the live builds: JCODE_BUILDS_DIR=/tmp/x/builds.
# Built only when mix is available (PATH, else the polianka-elixir pixi env). A failed build warns and leaves jcode
# unsupervised instead of failing a deploy whose binary is already installed. Installed atomically: tmp dir, then mv.
SUP_SRC="$REPO/elixir/jcode_supervisor"
if [ "${JCODE_SUPERVISOR_INSTALL:-1}" = 0 ]; then
  rm -rf "$B/versions/$H/jcode-supervisor"
elif [ -f "$SUP_SRC/mix.exs" ] && [ ! -x "$B/versions/$H/jcode-supervisor/bin/jcode-supervisor" ]; then
  SUP_PATH="$PATH"
  if ! command -v mix >/dev/null 2>&1; then
    for d in "$REPO/../.pixi/envs/default/bin" "$REPO/.pixi/envs/default/bin"; do
      if [ -x "$d/mix" ]; then SUP_PATH="$(cd "$d" && pwd):$PATH"; break; fi
    done
  fi
  if PATH="$SUP_PATH" command -v mix >/dev/null 2>&1; then
    if (cd "$SUP_SRC" && PATH="$SUP_PATH" MIX_ENV=prod mix release --overwrite --quiet); then
      jcode_refuse_if_dirty
      mkdir -p "$B/versions/$H"
      SUP_TMP="$B/versions/$H/jcode-supervisor.new.$$"
      rm -rf "$SUP_TMP"
      # cp -R, not -a: -a fails copying ACLs between some filesystems; modes (the x bits) survive either way.
      cp -R "$SUP_SRC/_build/prod/rel/jcode_supervisor" "$SUP_TMP"
      rm -rf "$B/versions/$H/jcode-supervisor"
      mv -T "$SUP_TMP" "$B/versions/$H/jcode-supervisor"
    else
      rm -rf "$B/versions/$H/jcode-supervisor"
      echo "warning: jcode-supervisor build failed, not installed (jcode runs unsupervised)" >&2
    fi
  else
    echo "note: mix not found, jcode-supervisor not built (jcode runs unsupervised)" >&2
  fi
fi
PREV_LINK="$(readlink "$B/current/jcode" 2>/dev/null || true)"
PREV_H=""
[ -n "$PREV_LINK" ] && PREV_H="$(basename "$(dirname "$PREV_LINK")")"
[ "$PREV_H" = "$H" ] && PREV_H=""
mkdir -p "$B/current"; ln -s "$B/versions/$H/jcode" "$B/current/jcode.new.$$" && mv -T "$B/current/jcode.new.$$" "$B/current/jcode"
printf '%s\n' "$H" > "$B/current-version"
# Health: the binary that `jcode` on PATH runs must answer --version. On failure current goes back to the previous build (atomic, like
# the repoint), current-version follows, and the verdict says what happened. Without a previous build there is nothing to go back to.
jcode_healthy() { timeout 60 "$B/current/jcode" --version >/dev/null 2>&1; }
deploy_verdict() { # <ok true|false> <line>: the run's record for core, when POLIANKA_ACTION_RESULT is set
  [ -n "${POLIANKA_ACTION_RESULT:-}" ] || return 0
  printf '{"state":"done","ok":%s,"line":"%s"}\n' "$1" "$2" > "$POLIANKA_ACTION_RESULT.tmp.$$" && mv -f "$POLIANKA_ACTION_RESULT.tmp.$$" "$POLIANKA_ACTION_RESULT"
}
if jcode_healthy; then
  deploy_verdict true "deploy $H is current (contains $SHA)"
  echo "jcode current → $H (contains $SHA)"
  exit 0
fi
echo "jcode $H failed its health check" >&2
if [ -z "$PREV_H" ] || [ ! -x "$B/versions/$PREV_H/jcode" ]; then
  deploy_verdict false "deploy $SHA failed its health check; no previous build to roll back to"
  exit 1
fi
ln -s "$B/versions/$PREV_H/jcode" "$B/current/jcode.prev.$$" && mv -T "$B/current/jcode.prev.$$" "$B/current/jcode"
printf '%s\n' "$PREV_H" > "$B/current-version"
if jcode_healthy; then NOTE="rolled back to $PREV_H"; else NOTE="rolled back to $PREV_H, which is not healthy either"; fi
echo "jcode $H rolled back: $NOTE" >&2
deploy_verdict false "deploy $SHA failed its health check: $NOTE"
exit 1
