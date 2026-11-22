#!/usr/bin/env bash
# Restart the polianka-elixir user unit on the release var/releases/current points at,
# reloading unit files first (cheap; picks up unit or drop-in edits), then wait for /health.
# Usage: scripts/restart.sh [--check]   (--check only runs the health check)
set -euo pipefail
unit=polianka-elixir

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

echo "release: $(readlink -f "$(dirname "$0")/../var/releases/current")"
systemctl --user daemon-reload
systemctl --user restart "$unit"
health
