#!/usr/bin/env bash
# hub-core-only-switch.sh: switch the live hub to the core role only (B9) in one command.
#   1. build the release of COMMIT (default: the main tip) without switching to it, unless it is current already
#   2. run scripts/hub-core-only-check.sh on that release (scratch data, free port); stop when it fails
#   3. back up the installed unit file to <unit>.bak-<UTC stamp> next to it
#   4. copy rel/polianka-elixir.service over it; the drop-ins (<unit>.d/) stay as they are
#   5. systemctl --user daemon-reload, then check the unit's effective POLIANKA_ROLE is core
#   6. point var/releases/current at the release (current.prev = the old one) and run scripts/restart.sh COMMIT,
#      which restarts the unit and waits for /health, then check /health says roles ["core"]
#   7. when 4-6 fail: restore the .bak (and current, if it still points at the new release), daemon-reload,
#      restart, health check; exit 1
# One line per step with the UTC time. Nothing live changes before step 3; steps 1-2 failing exit 1 untouched.
# Usage: scripts/hub-core-only-switch.sh [--dry-run] [COMMIT]   (--dry-run prints the steps, changes nothing)
# Test seams (never needed live): SWITCH_UNIT_DIR, SWITCH_SYSTEMCTL, SWITCH_DEPLOY, SWITCH_RESTART, SWITCH_CHECK,
# SWITCH_RELEASES, SWITCH_REL_UNIT.
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
UNIT=polianka-elixir
UNIT_DIR="${SWITCH_UNIT_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user}"
UNIT_FILE="$UNIT_DIR/$UNIT.service"
REL_UNIT="${SWITCH_REL_UNIT:-$ROOT/rel/$UNIT.service}"
read -r -a SYSTEMCTL <<<"${SWITCH_SYSTEMCTL:-systemctl --user}"
DEPLOY="${SWITCH_DEPLOY:-$ROOT/scripts/deploy.sh}"
RESTART="${SWITCH_RESTART:-$ROOT/scripts/restart.sh}"
CHECK="${SWITCH_CHECK:-$ROOT/scripts/hub-core-only-check.sh}"
RELS="${SWITCH_RELEASES:-$ROOT/var/releases}"

dry=0
commit=""
for a in "$@"; do
  case "$a" in
    --dry-run) dry=1 ;;
    -*) echo "usage: hub-core-only-switch.sh [--dry-run] [COMMIT]" >&2; exit 2 ;;
    *) commit="$a" ;;
  esac
done

step() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }
die() { step "STOP: $*"; exit 1; }

sha=$(git -C "$ROOT" rev-parse --verify --quiet "${commit:-main}^{commit}") || { echo "unknown commit: ${commit:-main}" >&2; exit 2; }
[[ -f "$UNIT_FILE" ]] || { echo "no installed unit file at $UNIT_FILE" >&2; exit 2; }
[[ -f "$REL_UNIT" ]] || { echo "no unit file at $REL_UNIT" >&2; exit 2; }
stamp=$(date -u +%Y%m%dT%H%M%SZ)
bak="$UNIT_FILE.bak-$stamp"
cur=$(readlink -f "$RELS/current" 2>/dev/null || true)

role_of_unit() {
  "${SYSTEMCTL[@]}" show "$UNIT" -p Environment --value | tr ' ' '\n' | sed -n 's/^POLIANKA_ROLE=//p' | tail -1
}

port_of_unit() {
  local p
  p=$("${SYSTEMCTL[@]}" show "$UNIT" -p Environment --value | tr ' ' '\n' | sed -n 's/^POLIANKA_PORT=//p' | tail -1)
  echo "${p:-8452}"
}

roles_core() {
  curl -fsS --max-time 5 "http://127.0.0.1:$(port_of_unit)/health" 2>/dev/null |
    python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("roles") == ["core"] else 1)'
}

if [[ $dry == 1 ]]; then
  step "dry run for commit $sha (nothing changes)"
  if [[ -n "$cur" && "$(cat "$cur/.commit" 2>/dev/null)" == "$sha" ]]; then
    step "1 build: none, var/releases/current is $sha already ($cur)"
  else
    step "1 build: would run PE_DEPLOY_MODE=build $DEPLOY $sha"
  fi
  step "2 check: would run $CHECK on that release; stop if it fails"
  step "3 backup: would copy $UNIT_FILE to $bak"
  step "4 install: would copy $REL_UNIT over $UNIT_FILE (drop-ins in $UNIT_FILE.d kept)"
  diff -u "$UNIT_FILE" "$REL_UNIT" | sed 's/^/    /' || true
  step "5 reload: would run ${SYSTEMCTL[*]} daemon-reload and require POLIANKA_ROLE=core"
  step "6 restart: would point $RELS/current at the release and run $RESTART $sha, then require roles [\"core\"]"
  step "7 on failure: would restore $bak, daemon-reload, restart $UNIT and check health"
  exit 0
fi

step "switch to the core-only hub at $sha"
if [[ -n "$cur" && "$(cat "$cur/.commit" 2>/dev/null)" == "$sha" ]]; then
  rel="$cur"
  step "1 build: none, var/releases/current is $sha already"
else
  step "1 build: PE_DEPLOY_MODE=build $DEPLOY $sha"
  out=$(PE_DEPLOY_MODE=build "$DEPLOY" "$sha") || die "build failed, nothing changed"
  rel=$(sed -n 's/^built: //p' <<<"$out" | tail -1)
  [[ -n "$rel" && -x "$rel/bin/polianka" ]] || die "build printed no release, nothing changed"
  step "1 build: $rel"
fi

step "2 check: $CHECK on $rel"
POLIANKA_RELEASE="$rel/bin/polianka" "$CHECK" || die "core-only check failed on $rel, nothing changed"
step "2 check: passed"

cp -p "$UNIT_FILE" "$bak" || die "could not back up $UNIT_FILE, nothing changed"
step "3 backup: $bak"

switched=0
rollback() {
  step "7 rollback: $1; restoring $bak"
  cp -p "$bak" "$UNIT_FILE" || { step "7 rollback: could not restore $bak by hand: cp $bak $UNIT_FILE"; exit 1; }
  "${SYSTEMCTL[@]}" daemon-reload
  if [[ $switched == 1 && -n "$cur" && "$(readlink -f "$RELS/current")" == "$rel" ]]; then
    ln -sfn "$cur" "$RELS/current.new" && mv -T "$RELS/current.new" "$RELS/current"
    step "7 rollback: var/releases/current -> $cur again"
  fi
  step "7 rollback: unit restored, daemon-reload done, restarting $UNIT"
  "${SYSTEMCTL[@]}" restart "$UNIT"
  if "$RESTART" --check; then step "7 rollback: healthy on the restored unit"; else step "7 rollback: NOT healthy, see systemctl --user status $UNIT"; fi
  exit 1
}

cp "$REL_UNIT" "$UNIT_FILE" || rollback "could not copy $REL_UNIT"
step "4 install: $REL_UNIT -> $UNIT_FILE (drop-ins kept)"

"${SYSTEMCTL[@]}" daemon-reload || rollback "daemon-reload failed"
role=$(role_of_unit)
[[ "$role" == core ]] || rollback "the unit's effective POLIANKA_ROLE is '$role', not core (a drop-in overrides it?)"
step "5 reload: done, effective POLIANKA_ROLE=core"

if [[ "$rel" != "$cur" ]]; then
  ln -sfn "$rel" "$RELS/current.new" && mv -T "$RELS/current.new" "$RELS/current" || rollback "could not switch $RELS/current"
  switched=1
  [[ -n "$cur" ]] && ln -sfn "$cur" "$RELS/current.prev"
  step "6 restart: var/releases/current -> $rel (current.prev -> ${cur:-none})"
fi
step "6 restart: $RESTART $sha"
"$RESTART" "$sha" || rollback "restart or health failed"
roles_core || rollback "healthy, but /health roles are not [\"core\"]"
step "6 restart: healthy, roles [\"core\"]"
step "done: hub runs core only at $sha; back out with: cp $bak $UNIT_FILE && ${SYSTEMCTL[*]} daemon-reload && ${SYSTEMCTL[*]} restart $UNIT"
