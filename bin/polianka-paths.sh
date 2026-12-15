#!/usr/bin/env bash
# The default topics dir, the same rule as Polianka.Paths.default_topics_dir/0: POLIANKA_TOPICS_DIR, else
# <fast disk>/polianka-data/topics when the fast local disk (POLIANKA_FAST_DISK, default /nvme1/$USER) is a directory
# (existence, not writability: sandboxed sessions see it read-only), else ${XDG_DATA_HOME:-$HOME/.local/share}/polianka/topics. Source it for polianka_default_topics_dir, or
# run it to print the path.
polianka_default_topics_dir() {
  if [ -n "${POLIANKA_TOPICS_DIR:-}" ]; then printf '%s\n' "$POLIANKA_TOPICS_DIR"; return; fi
  local fast="${POLIANKA_FAST_DISK:-/nvme1/${USER:-${LOGNAME:-polianka}}}"
  if [ -d "$fast" ]; then
    printf '%s\n' "$fast/polianka-data/topics"
  else
    printf '%s\n' "${XDG_DATA_HOME:-$HOME/.local/share}/polianka/topics"
  fi
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then polianka_default_topics_dir; fi
