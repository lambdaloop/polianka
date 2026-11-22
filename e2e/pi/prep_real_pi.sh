#!/usr/bin/env bash
# Prepare an isolated pi agent dir for e2e/pi/real_pi_test.exs: only the deepseek API key
# is copied from the user's pi auth (no OAuth logins, no extensions or packages, so the
# test pi can't reach the live hub). Prints the dir. Does not log in: if the key is
# missing it stops with exit 3.
# usage: e2e/pi/prep_real_pi.sh [DIR] [PROVIDER] [MODEL]
set -euo pipefail
dir="${1:-$(mktemp -d /tmp/pi-agent-XXXXXX)}"
provider="${2:-deepseek}"
model="${3:-deepseek-flash}"
src="${PI_SRC_AGENT_DIR:-$HOME/.pi/agent}/auth.json"
mkdir -p "$dir"
node -e '
const fs = require("fs");
const [src, dst, p] = process.argv.slice(1);
const a = JSON.parse(fs.readFileSync(src, "utf8"));
if (!a[p] || a[p].type !== "api_key") { console.error(`no ${p} api key in ${src}: log in first (not done here)`); process.exit(3); }
fs.writeFileSync(dst, JSON.stringify({ [p]: a[p] }), { mode: 0o600 });
' "$src" "$dir/auth.json" "$provider"
cat >"$dir/settings.json" <<EOF
{"defaultProvider":"$provider","defaultModel":"$model","defaultThinkingLevel":"off","packages":[],"extensions":[]}
EOF
echo "$dir"
