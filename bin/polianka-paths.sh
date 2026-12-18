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
# polianka_network_fs <dir>: prints the filesystem type and returns 0 when <dir> (or its nearest existing parent) is on
# a network filesystem, where two machines could share one topics dir. Returns 1 when local or when stat cannot tell.
polianka_network_fs() {
  local d=$1 t
  while [ ! -e "$d" ] && [ "$d" != / ]; do d=$(dirname "$d"); done
  t=$(stat -f -c %T "$d" 2>/dev/null) || return 1
  case "$t" in
    nfs | nfs4 | lustre | gpfs | ceph | cifs | smb2 | smbfs | fuse.sshfs | beegfs | afs | autofs) printf '%s\n' "$t" ;;
    *) return 1 ;;
  esac
}
if [ "${BASH_SOURCE[0]}" = "$0" ]; then polianka_default_topics_dir; fi
