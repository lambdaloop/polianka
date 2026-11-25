#!/bin/sh
# Load-test TEST instance: the same code as the release, run as `MIX_ENV=prod mix run --no-halt`
# with its own data dir, port and fake LLM. Never the live hub or live core.db.
#   run.sh up <run-dir> <port> <llm-port>   start fake LLM + instance, wait for setup.json
#   run.sh vmdown <run-dir>                  stop only the instance VM (daemons survive, hub restart test)
#   run.sh down <run-dir>                    stop instance and fake LLM, reap daemons (by pid and run-dir env)
#   run.sh status <run-dir> <port>
# Why mix run and not bin/polianka: the sandbox denies Erlang distribution ports (epmd, 4370-4379),
# and the release's `start` needs them for its rpc tooling. The code path is identical (prod env).
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PE=${PE_MAIN:-/groups/karashchuk/home/karashchukl/projects/pi/polianka-elixir}
CMD="${1:?up|down|status}"; RUN="${2:?run dir}"
case "$RUN" in /*) ;; *) RUN="$PWD/$RUN" ;; esac
JCODE=$(readlink -f "$HOME/.local/bin/jcode")
mkdir -p "$RUN/data/edge/home" "$RUN/tmp" "$RUN/backups" "$RUN/rollback" "$RUN/jcode-home"
chmod 700 "$RUN/data"

llm_port() { cat "$RUN/tmp/llm.port" 2>/dev/null; }
alive() { [ -s "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null; }

case "$CMD" in
  up)
    PORT="${3:?port}"; LLM="${4:?llm port}"
    if curl -fs -m 2 "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then echo "already up on $PORT"; exit 0; fi
    # Fake OpenAI-compatible LLM for every jcode session on this instance (scripted turns).
    if ! alive "$RUN/tmp/llm.pid"; then
      rm -f "$RUN/tmp/llm.port"
      ( cd "$ROOT" && exec setsid env FAKE_LLM_LOG="$RUN/llm.log" python3 test/support/fake_llm.py "$LLM" </dev/null >"$RUN/tmp/llm.port" 2>"$RUN/tmp/llm.err" ) &
      echo $! > "$RUN/tmp/llm.pid"
      sleep 1
    fi
    # Edge home config: jcode sessions of this instance talk to the fake LLM only.
    cat > "$RUN/data/edge/home/config.toml" <<EOF
[provider]
default_provider = "fake"
default_model = "fake"

[providers.fake]
type = "openai-compatible"
base_url = "http://127.0.0.1:$LLM/v1"
auth = "none"
default_model = "fake"
requires_api_key = false

[[providers.fake.models]]
id = "fake"
EOF
    if [ "${LT_RESTART:-0}" = 1 ] && [ -s "$RUN/setup.json" ]; then mv -f "$RUN/setup.json" "$RUN/setup.prev.json"; fi
    rm -f "$RUN/setup.json" "$RUN/tmp/instance.pid"
    # run from the worktree (the code under test), toolchain from the main checkout's pixi env
    ( cd "$ROOT" && exec setsid env -i HOME="$HOME" LANG=C.UTF-8 \
        PATH="$PE/.pixi/envs/default/bin:/usr/bin:/bin" \
        MIX_ENV=prod MIX_HOME="$ROOT/var/mix-home" HEX_HOME="$ROOT/var/mix-home/hex" \
        PE_ROOT="$PE" JCODE_HOME="$RUN/jcode-home" JCODE_TEST_SESSION=1 \
        POLIANKA_ROLE=core,edge POLIANKA_DATA="$RUN/data" POLIANKA_PORT="$PORT" POLIANKA_BIND=127.0.0.1 \
        POLIANKA_EDGE=loadtest POLIANKA_JCODE_BIN="$JCODE" POLIANKA_BACKUP_DIR="$RUN/backups" \
        POLIANKA_BLOB_MIRROR=0 POLIANKA_ROLLBACK_DB="$RUN/rollback/hub-events.db" \
        "ELIXIR_ERL_OPTIONS=${LT_ERL:-+SDio 64}" \
        LT_RUN="$RUN" POLIANKA_CACHE="$RUN/cache" POLIANKA_EXPORT="$RUN/export" \
        ${LT_RESTART:+LT_RESTART=$LT_RESTART} ${LT_SHIM:+LD_PRELOAD=$LT_SHIM} ${LT_SHIM_PREFIX:+LT_SHIM_PREFIX=$LT_SHIM_PREFIX} ${LT_SHIM_CTL:+LT_SHIM_CTL=$LT_SHIM_CTL} \
        mix run --no-halt "$ROOT/scripts/loadtest/setup.exs" </dev/null >>"$RUN/tmp/instance.log" 2>&1 ) &
    echo $! > "$RUN/tmp/instance.pid"
    # setsid makes the child a session and group leader: pid == pgid, so `down` can signal the whole group
    i=0
    until [ -s "$RUN/setup.json" ]; do
      i=$((i+1)); [ "$i" -gt 180 ] && { echo "no setup.json after 180 s, see $RUN/tmp/instance.log" >&2; exit 1; }
      sleep 1
    done
    echo "up: port $PORT llm $LLM run $RUN jcode $JCODE"; cat "$RUN/setup.json"; echo
    ;;
  vmdown)
    # stop only the instance (its VM group); session daemons keep running, as after a hub restart
    if alive "$RUN/tmp/instance.pid"; then kill -TERM -- -"$(cat "$RUN/tmp/instance.pid")" 2>/dev/null || true; fi
    rm -f "$RUN/tmp/instance.pid"; sleep 3; echo "vmdown: instance stopped, daemons left running"
    ;;
  down)
    for f in "$RUN/tmp/instance.pid" "$RUN/tmp/llm.pid"; do
      if alive "$f"; then kill -TERM -- -"$(cat "$f")" 2>/dev/null || kill -TERM "$(cat "$f")" 2>/dev/null || true; fi
      rm -f "$f"
    done
    sleep 3
    # daemons are setsid-detached on purpose, so reap them by their run-dir env
    python3 "$(dirname "$0")/reap.py" "$RUN" || true
    echo "down"
    ;;
  status)
    PORT="${3:?port}"
    curl -fs -m 5 "http://127.0.0.1:$PORT/health" && echo " (instance)" || echo "down on $PORT"
    ;;
  *) echo "usage: run.sh up|vmdown|down|status ..." >&2; exit 2 ;;
esac
