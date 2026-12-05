#!/usr/bin/env bash
# Restart the polianka-elixir user unit on the release var/releases/current points at,
# reloading unit files first (cheap; picks up unit or drop-in edits), then wait for /health.
# Usage: scripts/restart.sh [--check | commit]   (--check only runs the health check)
#   commit: the commit to run (default: the main branch tip). It must be on main; the checkout is detached at it, and it is
#           built first (deploy.sh) when var/releases/current is another commit.
# Refuses (exit 5) when the checkout has changed tracked or untracked source files (names them); --check is not refused.
# Exit 6: run from a topic sandbox (POLIANKA_ROLE=topic), which has no node name or cookie; use hub_action instead.
set -euo pipefail
# Topic sandboxes run with POLIANKA_ROLE=topic (rel/env.sh): no node name and no cookie. Refuse here with the route
# that works (exit 6); --check only runs the health check and still runs.
if [[ "${POLIANKA_ROLE:-}" == topic || "${RELEASE_DISTRIBUTION:-}" == none ]]; then
  case " $* " in
    *" --check "*) ;;
    *) echo "restart.sh cannot restart the node from a topic sandbox (no node name or cookie). Ask for it with hub_action restart-polianka-elixir (the manager's request runs this script on the host). Exit 6." >&2; exit 6 ;;
  esac
fi
unit=polianka-elixir
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

port() {
  # The cutover drop-in overrides POLIANKA_PORT; read the effective environment of the unit.
  local p
  p=$(systemctl --user show "$unit" -p Environment --value | tr ' ' '\n' | sed -n 's/^POLIANKA_PORT=//p' | tail -1)
  echo "${p:-8452}"
}

health() {
  local url="http://127.0.0.1:$(port)/health" i
  for i in $(seq 1 90); do
    if out=$(curl -fsS --max-time 3 "$url" 2>/dev/null) && grep -q '"ok":true' <<<"$out"; then
      echo "healthy: $url $out"
      return 0
    fi
    sleep 1
  done
  echo "not healthy after 90 s: $url" >&2
  systemctl --user status "$unit" --no-pager -n 20 >&2 || true
  return 1
}

if [[ "${1:-}" == "--check" ]]; then
  health
  exit
fi

case "${1:-}" in -*) echo "usage: restart.sh [--check | commit]" >&2; exit 2 ;; esac
. "$ROOT/scripts/build-env.sh"
pe_lock || exit 1
pe_refuse_if_dirty || exit 5
sha=$(pe_resolve_commit "${1:-}") || exit 5
pe_detach_at "$sha" || exit 5
trap 'pe_reattach_main "$sha"' EXIT
if [ "$(cat "$(readlink -f "$ROOT/var/releases/current" 2>/dev/null)/.commit" 2>/dev/null || true)" != "$sha" ]; then
  echo "building $sha: var/releases/current is another commit" >&2
  "$ROOT/scripts/deploy.sh" "$sha" >&2 || exit 4
fi

# If the new release does not come up healthy, switch back to the release that was current before it
# (deploy.sh keeps it as current.prev) and restart again, so a bad build never leaves the hub down.
rels="$ROOT/var/releases"
cur=$(readlink -f "$rels/current")
prev=$(readlink -f "$rels/current.prev" 2>/dev/null || true)
echo "release: $cur (commit $(cat "$cur/.commit" 2>/dev/null || echo unknown))"
systemctl --user daemon-reload
systemctl --user restart "$unit"
if health; then exit 0; fi
if [ -n "$prev" ] && [ "$prev" != "$cur" ] && [ -x "$prev/bin/polianka" ]; then
  echo "ROLLBACK: $cur is not healthy, switching back to $prev" >&2
  ln -sfn "$prev" "$rels/current.new" && mv -T "$rels/current.new" "$rels/current"
  ln -sfn "$cur" "$rels/current.failed"
  systemctl --user restart "$unit"
  health && echo "rolled back to $prev (the failed release is var/releases/current.failed)" >&2
fi
exit 1
