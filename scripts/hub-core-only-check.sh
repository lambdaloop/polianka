#!/usr/bin/env bash
# hub-core-only-check.sh: before the hub's unit drops the edge role (POLIANKA_ROLE=core), boot the release with
# role core on a scratch data dir and a free loopback port and check what the live hub needs from it:
#   1. /health answers ok with roles exactly ["core"] (no edge),
#   2. /ws/topic is served: a smoke-mode hello with a scratch pairing token passes auth and gets the topic link's
#      verdict (welcome, or nack not_home for this topic the scratch hub has no owner row for). A bad token closes.
# Nothing live is touched: own data dir, HOME, cwd, topics dir, no distribution (no node name, no epmd), the
# hosts db pointed at nothing. Exits 0 when both pass, 1 when a check fails, 2 on a usage error.
#   POLIANKA_RELEASE   the release's bin/polianka (default: <repo>/var/releases/current/bin/polianka)
#   CHECK_PORT         port to listen on (default: a free one)
#   CHECK_WAIT         seconds to wait for /health (default 90)
#   CHECK_BASE         where the scratch dir goes (default /nvme1/$USER when writable, else $TMPDIR)
#   CHECK_KEEP         1: keep the scratch dir (its boot.log) after the run
set -uo pipefail
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
REL="${POLIANKA_RELEASE:-$ROOT/var/releases/current/bin/polianka}"
WAIT="${CHECK_WAIT:-90}"
[[ -x "$REL" ]] || { echo "hub-core-only-check: no executable release at $REL" >&2; exit 2; }
command -v python3 >/dev/null || { echo "hub-core-only-check: python3 is required" >&2; exit 2; }

base="${CHECK_BASE:-/nvme1/${USER:-$(id -un)}}"
[[ -d "$base" && -w "$base" ]] || base="${TMPDIR:-/tmp}"
S="$(mktemp -d "$base/polianka-corecheck.XXXXXX")"
PORT="${CHECK_PORT:-$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')}"
TOKEN="$(head -c 18 /dev/urandom | base64 | tr -d '/+=')"
mkdir -p "$S/data" "$S/home" "$S/topics" "$S/backups"
pid=""

cleanup() {
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null
    for _ in $(seq 1 60); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$pid" 2>/dev/null || true
  fi
  if [[ "${CHECK_KEEP:-}" == 1 ]]; then echo "scratch kept: $S"; else rm -rf "$S"; fi
}
trap cleanup EXIT

(
  cd "$S" || exit 1
  exec env -u POLIANKA_REMOTE_EDGES -u POLIANKA_USERS_DB -u RELEASE_NODE -u RELEASE_COOKIE \
    HOME="$S/home" \
    POLIANKA_ROLE=core \
    POLIANKA_PORT="$PORT" \
    POLIANKA_BIND=127.0.0.1 \
    POLIANKA_TOPIC_LINK=1 \
    POLIANKA_DATA="$S/data" \
    POLIANKA_TOPICS_DIR="$S/topics" \
    POLIANKA_BACKUP_DIR="$S/backups" \
    POLIANKA_BLOB_MIRROR=0 \
    POLIANKA_EXPORT="$S/export" \
    POLIANKA_CACHE="$S/cache" \
    POLIANKA_HOSTS_DB="$S/no-hosts.db" \
    POLIANKA_EXT_TOKENS="corecheck:$TOKEN" \
    RELEASE_DISTRIBUTION=none \
    "$REL" start
) >"$S/boot.log" 2>&1 &
pid=$!

fail=0
health=""
for _ in $(seq 1 $((WAIT * 2))); do
  kill -0 "$pid" 2>/dev/null || break
  health="$(curl -fsS --max-time 2 "http://127.0.0.1:$PORT/health" 2>/dev/null)" && break
  health=""
  sleep 0.5
done

if [[ -z "$health" ]]; then
  echo "FAIL health: no answer on port $PORT within ${WAIT}s"
  tail -n 20 "$S/boot.log" | sed 's/^/  boot: /'
  exit 1
fi

roles="$(jq -c '.roles' <<<"$health" 2>/dev/null)"
ok="$(jq -r '.ok' <<<"$health" 2>/dev/null)"
if [[ "$ok" == true && "$roles" == '["core"]' ]]; then
  echo "ok   health: ok true, roles $roles"
else
  echo "FAIL health: ok $ok, roles $roles (want [\"core\"], no edge)"
  fail=1
fi

# a raw websocket client (stdlib only): upgrade, one masked text frame, read the first reply frame
ws="$(python3 - "$PORT" "$TOKEN" <<'PY'
import base64, json, os, socket, struct, sys
port, token = int(sys.argv[1]), sys.argv[2]
s = socket.create_connection(("127.0.0.1", port), timeout=10)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall((f"GET /ws/topic HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
buf = b""
while b"\r\n\r\n" not in buf:
    c = s.recv(4096)
    if not c: break
    buf += c
head, _, rest = buf.partition(b"\r\n\r\n")
status = head.split(b"\r\n")[0].decode(errors="replace")
if " 101 " not in status + " ":
    print(json.dumps({"error": "no upgrade: " + status})); sys.exit(0)
hello = {"t": "hello", "proto": 1, "mode": "smoke", "topic": "t_corecheck", "home": "corecheck", "node_epoch": 1,
         "window_epoch": 0, "schema_version": 1, "head_seq": 0, "acked_seq": 0, "catalog_version": 0,
         "inbox_seen": 0, "release": "corecheck", "caps": [], "token": token}
p = json.dumps(hello).encode()
m = os.urandom(4)
hdr = bytes([0x81]) + (bytes([0x80 | len(p)]) if len(p) < 126 else bytes([0x80 | 126]) + struct.pack(">H", len(p)))
s.sendall(hdr + m + bytes(b ^ m[i % 4] for i, b in enumerate(p)))
def need(n):
    global rest
    while len(rest) < n:
        c = s.recv(65536)
        if not c: raise EOFError
        rest += c
    out, rest = rest[:n], rest[n:]
    return out
try:
    b0, b1 = need(2)
    n = b1 & 0x7F
    if n == 126: n = struct.unpack(">H", need(2))[0]
    elif n == 127: n = struct.unpack(">Q", need(8))[0]
    data = need(n)
except (EOFError, socket.timeout) as e:
    print(json.dumps({"error": "no reply frame: " + type(e).__name__})); sys.exit(0)
if b0 & 0x0F == 8:
    code = struct.unpack(">H", data[:2])[0] if len(data) >= 2 else None
    print(json.dumps({"error": f"closed {code} {data[2:].decode(errors='replace')}"}))
else:
    print(data.decode(errors="replace"))
PY
)"

t="$(jq -r '.t // empty' <<<"$ws" 2>/dev/null)"
reason="$(jq -r '.reason // empty' <<<"$ws" 2>/dev/null)"
if [[ "$t" == welcome ]]; then
  echo "ok   ws/topic: smoke hello -> welcome"
elif [[ "$t" == nack && "$reason" == not_home ]]; then
  echo "ok   ws/topic: smoke hello -> nack not_home (authenticated, owner verdict given)"
else
  echo "FAIL ws/topic: $(jq -r '.error // empty' <<<"$ws" 2>/dev/null || true) ${ws:0:200}"
  fail=1
fi

exit "$fail"
