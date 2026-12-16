#!/usr/bin/env bash
# Remove old release dirs, never one a topic node still runs from.
# Usage: prune-releases.sh RELEASES_DIR KEEP_NEWEST [KEEP_DIR...]
# Skips KEEP_DIR (full paths) and the KEEP_NEWEST newest other entries, removes the rest, except:
#  - an entry whose <entry>/.in-use lock is held (topic nodes lock their boot release shared, see
#    lib/polianka/topic_node/holders.ex). Its priv files (MuonTrap's port binary) are read at run time, so deleting
#    it breaks every watch check on that node. A lock that cannot be tested counts as held.
#  - a symlink entry and the release it points to: a symlink is an alias a node may boot from (a stand-in for a
#    pruned release name), so it and its target stay. A symlink whose target is gone is removed.
# Prints one line per entry kept for its lock or alias, or removed.
set -u
dir=${1:?usage: prune-releases.sh RELEASES_DIR KEEP_NEWEST [KEEP_DIR...]}
keep_n=${2:?usage: prune-releases.sh RELEASES_DIR KEEP_NEWEST [KEEP_DIR...]}
shift 2
keep=" $* "
for l in "$dir"/*; do
  [ -L "$l" ] || continue
  if [ -d "$l" ]; then keep="$keep $l $(readlink -f "$l") "
  else rm -f "$l"; echo "removed: $l (dangling)"; fi
done
n=0
while IFS= read -r d; do
  d="${d%/}"
  case "$keep" in *" $d "*) continue ;; esac
  n=$((n+1))
  [ "$n" -le "$keep_n" ] && continue
  if [ -e "$d/.in-use" ] && ! flock -n -x "$d/.in-use" true 2>/dev/null; then
    echo "kept (in use): $d"
    continue
  fi
  rm -rf "$d" 2>/dev/null || true
  echo "removed: $d"
done < <(ls -1dt "$dir"/*/ 2>/dev/null)
