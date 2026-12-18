#!/usr/bin/env bash
# scripts/install.sh: install the hub on this machine in one command, from a clone of the repo.
#   1 doctor (stops on FAIL)   2 toolchain + deps (pixi, mix deps.get)   3 build and switch a release (scripts/deploy.sh)
#   4 systemd user unit from rel/polianka-elixir.service.in, enabled and started (an existing unit is kept)
#   5 wait for the web UI, then prepare topic nodes (bin/polianka-migrate node-setup)
#   6 link bin/polianka, bin/pjcode, bin/polianka-node into ~/.local/bin   7 print the URL and the first-account step
# Safe to run again: every step checks what is already there.
# Flags: --no-systemd (run detached, no unit) --port N (8452) --bind ADDR (127.0.0.1) --data DIR (<repo>/var/data)
#        --name NAME (what the hub calls you, kept as user_display_name in <data>/config.toml; unset = "you" in the UI,
#        "the user" to agents; an existing user_display_name in that file is kept)
#        --scheduler lsf|none (cluster job scheduler, kept as job_scheduler in <data>/config.toml; default none,
#        an existing job_scheduler in that file is kept)
#        --force-unit (rewrite an existing unit) --dry-run (print the steps, change nothing)
# Second machine (a topic node of a hub elsewhere, no hub here): --node [--hub URL] [--alias NAME] [--insecure]
#        [--no-tls-verify]: 1 doctor --node  2 toolchain  3 build the release  4 link launchers  5 polianka pair
#        (alias default: hostname -s); without --hub the pair step only prints the command to run later.
# With INSTALL_LIB=1 it only defines its functions (render_unit <template> <out>, write_settings <file> <key> <value>),
# for the tests.
set -euo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
. "$ROOT/bin/polianka-paths.sh"

UNIT_NAME=polianka-elixir
UNIT_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
BIN_DIR="$HOME/.local/bin"

# render_unit <template> <out>: fill @ROOT@ @PORT@ @BIND@ @DATA@ @TOPICS@ @JCODE_BIN@ from the variables of the
# same names; a line whose value is empty is dropped (an empty POLIANKA_JCODE_BIN would pin no binary).
render_unit() {
  local line out=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=@JCODE_BIN@) [ -n "$JCODE_BIN" ] || continue ;; esac
    line=${line//@ROOT@/$ROOT}
    line=${line//@PORT@/$PORT}
    line=${line//@BIND@/$BIND}
    line=${line//@DATA@/$DATA}
    line=${line//@TOPICS@/$TOPICS}
    line=${line//@JCODE_BIN@/$JCODE_BIN}
    out+="$line"$'\n'
  done <"$1"
  mkdir -p "$(dirname "$2")"
  printf '%s' "$out" >"$2.tmp.$$" && mv "$2.tmp.$$" "$2"
}

# write_settings <file> <key> <value>: add `key = "value"` to the install config file (the hub's <data>/config.toml,
# a layer of Polianka.Config), creating it; a key already in the file keeps its value. The value must hold no quote
# or backslash (the flags are checked before).
write_settings() {
  local file=$1 key=$2 value=$3
  mkdir -p "$(dirname "$file")"
  if [ -f "$file" ] && grep -Eq "^[[:space:]]*$key[[:space:]]*=" "$file"; then
    echo "   $file already sets $key: kept"
    return 0
  fi
  if [ -s "$file" ] && [ -n "$(tail -c1 "$file")" ]; then echo >>"$file"; fi
  printf '%s = "%s"\n' "$key" "$value" >>"$file"
  chmod 600 "$file"
  echo "   wrote $key to $file"
}

find_jcode() {
  if [ -n "${POLIANKA_JCODE_BIN:-}" ] && [ -x "$POLIANKA_JCODE_BIN" ]; then echo "$POLIANKA_JCODE_BIN"
  elif command -v jcode >/dev/null 2>&1; then readlink -f "$(command -v jcode)"
  elif [ -x "$ROOT/jcode/target/release/jcode" ]; then echo "$ROOT/jcode/target/release/jcode"
  fi
}

[ "${INSTALL_LIB:-0}" = 1 ] && return 0 2>/dev/null

NO_SYSTEMD=0 FORCE_UNIT=0 DRY=0 NAME="${POLIANKA_USER_DISPLAY_NAME:-}" SCHEDULER=none
NODE=0 HUB="" ALIAS="" PAIR_FLAGS=() HUB_FLAGS=() NODE_FLAGS=()
PORT="${POLIANKA_PORT:-8452}" BIND="${POLIANKA_BIND:-127.0.0.1}" DATA="${POLIANKA_DATA:-$ROOT/var/data}"
while [ $# -gt 0 ]; do
  f=$1
  case "$f" in --port | --bind | --data | --name | --scheduler | --force-unit | --no-systemd) HUB_FLAGS+=("$f") ;; esac
  case "$f" in --hub | --alias | --insecure | --no-tls-verify) NODE_FLAGS+=("$f") ;; esac
  case "$1" in
    --no-systemd) NO_SYSTEMD=1 ;;
    --force-unit) FORCE_UNIT=1 ;;
    --dry-run) DRY=1 ;;
    --port) PORT="${2:?--port needs a number}"; shift ;;
    --bind) BIND="${2:?--bind needs an address}"; shift ;;
    --data) DATA="${2:?--data needs a dir}"; shift ;;
    --name) NAME="${2:?--name needs a name}"; shift ;;
    --scheduler) SCHEDULER="${2:?--scheduler needs lsf or none}"; shift ;;
    --node) NODE=1 ;;
    --hub) HUB="${2:?--hub needs a URL}"; shift ;;
    --alias) ALIAS="${2:?--alias needs a name}"; shift ;;
    --insecure | --no-tls-verify) PAIR_FLAGS+=("$1") ;;
    -h | --help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "install.sh: unknown flag $1" >&2; exit 2 ;;
  esac
  shift
done
if [ "$NODE" = 1 ] && [ ${#HUB_FLAGS[@]} -gt 0 ]; then
  echo "install.sh: --node installs no hub, so ${HUB_FLAGS[*]} does not apply" >&2; exit 2
fi
if [ "$NODE" = 0 ] && [ ${#NODE_FLAGS[@]} -gt 0 ]; then
  echo "install.sh: ${NODE_FLAGS[*]} needs --node" >&2; exit 2
fi
case "$PORT" in '' | *[!0-9]*) echo "install.sh: --port must be a number" >&2; exit 2 ;; esac
case "$SCHEDULER" in lsf | none) ;; *) echo "install.sh: --scheduler must be lsf or none" >&2; exit 2 ;; esac
case "$NAME" in *[\"\\%\$]* | *$'\n'*) echo "install.sh: --name cannot contain quotes, backslashes, % or \$" >&2; exit 2 ;; esac
DATA="$(realpath -m "$DATA")"
TOPICS="$(polianka_default_topics_dir)"
JCODE_BIN="$(find_jcode || true)"
UNIT="$UNIT_DIR/$UNIT_NAME.service"
export POLIANKA_PORT="$PORT" POLIANKA_BIND="$BIND" POLIANKA_DATA="$DATA" POLIANKA_TOPICS_DIR="$TOPICS" POLIANKA_TOPIC_LINK=1
[ -n "$NAME" ] && export POLIANKA_USER_DISPLAY_NAME="$NAME"
[ -n "$JCODE_BIN" ] && export POLIANKA_JCODE_BIN="$JCODE_BIN"

step() { echo "== $*"; }
run() { if [ "$DRY" = 1 ]; then echo "   would run: $*"; else "$@"; fi; }
toolchain() {
  run bash -c "cd '$ROOT' && pixi install && PATH='$ROOT/.pixi/envs/default/bin':\$PATH MIX_HOME='$ROOT/var/mix' HEX_HOME='$ROOT/var/hex' sh -c 'mix local.hex --force --if-missing && mix local.rebar --force --if-missing && mix deps.get'"
}
link_launchers() {
  [ -d "$BIN_DIR" ] || run mkdir -p "$BIN_DIR"
  for b in polianka pjcode polianka-node; do
    dst="$BIN_DIR/$b"
    if [ "$(readlink -f "$dst" 2>/dev/null)" = "$ROOT/bin/$b" ]; then echo "   $b: already linked"
    elif [ -e "$dst" ] || [ -L "$dst" ]; then echo "   $b: $dst is something else, left alone"
    else run ln -s "$ROOT/bin/$b" "$dst"; fi
  done
  case ":$PATH:" in *":$BIN_DIR:"*) ;; *) echo "   note: $BIN_DIR is not on your PATH; add it in your shell profile" ;; esac
}

# a second machine: a release and launchers for topic nodes, paired with the hub elsewhere; no unit, no hub here
if [ "$NODE" = 1 ]; then
  ALIAS="${ALIAS:-$(hostname -s)}"
  step "1/5 check this machine (scripts/doctor.sh --node)"
  doctor_flags=(--node)
  [ -n "$HUB" ] && doctor_flags+=(--hub "$HUB")
  if ! "$ROOT/scripts/doctor.sh" --quiet "${doctor_flags[@]}"; then
    if [ "$DRY" = 1 ]; then echo "   (dry run: an install would stop here)"
    else echo "install.sh: fix the FAIL lines above, then run it again" >&2; exit 1; fi
  fi
  step "2/5 toolchain and dependencies (pixi install, mix deps.get)"
  toolchain
  step "3/5 build the release (scripts/deploy.sh, release only: topic nodes start from it)"
  if [ "$DRY" = 1 ]; then run env PE_DEPLOY_MODE=systemd "$ROOT/scripts/deploy.sh"
  else env PE_DEPLOY_MODE=systemd "$ROOT/scripts/deploy.sh" | grep -v '^restart with:'; fi
  step "4/5 link the launchers into $BIN_DIR"
  link_launchers
  pair=("$ROOT/bin/polianka-pair" --hub "$HUB" --alias "$ALIAS" "${PAIR_FLAGS[@]}")
  if [ -z "$HUB" ]; then
    step "5/5 pair with the hub: skipped (no --hub)"
    echo "   run later: polianka pair --hub <hub URL> --alias $ALIAS ${PAIR_FLAGS[*]}"
  else
    step "5/5 pair with the hub $HUB as $ALIAS (approve the code on the hub)"
    if [ "$DRY" = 1 ]; then pair+=(--dry-run); fi
    echo "   running: ${pair[*]#"$ROOT/"}"
    "${pair[@]}"
  fi
  echo "== done"
  echo "   a topic:       cd <your project> && pjcode"
  echo "   check:         scripts/doctor.sh --node"
  exit 0
fi

step "1/7 check this machine (scripts/doctor.sh)"
doctor_flags=()
[ "$NO_SYSTEMD" = 1 ] && doctor_flags+=(--no-systemd)
if ! "$ROOT/scripts/doctor.sh" --quiet "${doctor_flags[@]}"; then
  if [ "$DRY" = 1 ]; then echo "   (dry run: an install would stop here)"
  else echo "install.sh: fix the FAIL lines above, then run it again" >&2; exit 1; fi
fi

step "2/7 toolchain and dependencies (pixi install, mix deps.get)"
toolchain

if [ -n "$NAME" ]; then
  if [ "$DRY" = 1 ]; then echo "   would write user_display_name = \"$NAME\" to $DATA/config.toml (unless it already sets one)"
  else write_settings "$DATA/config.toml" user_display_name "$NAME"; fi
fi
# always written, so the hub never takes this file for one from before the setting (it would pin lsf)
if [ "$DRY" = 1 ]; then echo "   would write job_scheduler = \"$SCHEDULER\" to $DATA/config.toml (unless it already sets one)"
else write_settings "$DATA/config.toml" job_scheduler "$SCHEDULER"; fi

step "3/7 build the release (scripts/deploy.sh)"
if [ "$NO_SYSTEMD" = 1 ]; then run env PE_DEPLOY_MODE=direct "$ROOT/scripts/deploy.sh"
else run env PE_DEPLOY_MODE=systemd "$ROOT/scripts/deploy.sh"; fi

if [ "$NO_SYSTEMD" = 1 ]; then
  step "4/7 systemd unit: skipped (--no-systemd; the hub was started detached and will not restart on its own)"
else
  step "4/7 systemd user unit $UNIT"
  if [ -e "$UNIT" ] && [ "$FORCE_UNIT" = 0 ]; then
    echo "   keeping the existing unit (rewrite it with --force-unit)"
  elif [ "$DRY" = 1 ]; then
    echo "   would write $UNIT (port $PORT, bind $BIND, data $DATA, topics $TOPICS, jcode ${JCODE_BIN:-none})"
  else
    [ -L "$UNIT" ] && rm -f "$UNIT"   # --force-unit replaces a symlink with a file, never writes through it
    render_unit "$ROOT/rel/polianka-elixir.service.in" "$UNIT"
  fi
  run systemctl --user daemon-reload
  run systemctl --user enable "$UNIT_NAME"
  run systemctl --user restart "$UNIT_NAME"
fi

step "5/7 wait for http://127.0.0.1:$PORT/login, then prepare topic nodes"
if [ "$DRY" = 1 ]; then
  echo "   would wait up to 30 s, then run: bin/polianka-migrate node-setup"
else
  up=0
  for _ in $(seq 1 60); do curl -fsS -o /dev/null "http://127.0.0.1:$PORT/login" 2>/dev/null && { up=1; break; }; sleep 0.5; done
  if [ "$up" = 0 ]; then
    echo "install.sh: the hub did not answer in 30 s; see: journalctl --user -u $UNIT_NAME" >&2; exit 1
  fi
  if [ -z "$JCODE_BIN" ]; then
    echo "   no jcode yet: topic nodes are not prepared; build it, then run: POLIANKA_DATA=$DATA bin/polianka-migrate node-setup"
  else
    "$ROOT/bin/polianka-migrate" node-setup || echo "   node-setup failed: run it again later with POLIANKA_DATA=$DATA bin/polianka-migrate node-setup"
  fi
fi

step "6/7 link the launchers into $BIN_DIR"
link_launchers

step "7/7 done"
echo "   web UI:        http://127.0.0.1:$PORT  (listening on $BIND)"
if [ -s "$DATA/setup_token" ]; then
  echo "   first account: open http://127.0.0.1:$PORT/login and paste the token from $DATA/setup_token"
else
  echo "   first account: open http://127.0.0.1:$PORT/login (a setup token appears in $DATA/setup_token until one exists)"
fi
echo "   a topic:       cd <your project> && pjcode"
echo "   check:         scripts/doctor.sh"
