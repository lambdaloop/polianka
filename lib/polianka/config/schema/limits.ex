defmodule Polianka.Config.Schema.Limits do
  @moduledoc "Declared config keys: Size, count and policy limits."
  alias Polianka.Config.Schema.Key

  @entries [
    {:queue_sample_min, :int, 10, :limits, [:global, :user],
     "slow.log gets a queue_len line each health tick when a topic, edge, session or writer mailbox is this long"},
    {:actions_call_timeout, :int, 2500, :limits, [:global, :user],
     "call timeout of the actions server (tests raise it under full-suite load)"},
    {:backup_hours, :list, [3], :policy, [:global, :user],
     "hours of the day at which the event store makes its scheduled backup"},
    {:blocklist, :list, [], :policy, [:global, :user],
     "sandbox blocklist: paths denied entirely and paths forced read-only, merged with the built-in list"},
    {:broker, :list, [], :policy, [:global, :user],
     "broker options (server name and emit function) for tool approvals"},
    {:cli_open, :list, [], :policy, [:global, :user],
     "options of the `polianka topic` commands (api module, state dir, host, wait time)"},
    {:counters_threshold, :int, 20, :limits, [:global, :user],
     "how many events in the counters window raise the alarm"},
    {:dirty_scan_max, :int, 6, :limits, [:global, :user],
     "how many `git ls-files` dirty scans run at once across all trees (the rest wait)"},
    {:max_upload_bytes, :int, 200 * 1024 * 1024, :limits, [:global, :user], "largest accepted upload in bytes"},
    {:roles, :list, [], :policy, [:global, :user], "roles this node runs (hub, edge); nil runs all"},
    {:subcall, :list, [], :policy, [:global, :user],
     "subcall options (triage model and the private jcode home settings)"},
    {:worktree_spares, :int, 4, :limits, [:global, :user], "how many spare worktrees a repo keeps ready"},
    {:worktree_spares_cap, :int, 8, :limits, [:global, :user],
     "most spare worktrees a repo may hold including taken and recycled ones"},
    {:janitor_tmp_days, :int, 7, :limits, [:global, :user], "var/tmp entries older than this many days are deleted"},
    {:launch_relaunch_slots, :int, 4, :limits, [:global, :user],
     "most jcode daemon relaunches (access, stale sandbox, restarts) booting at once; new sessions always go first"},
    {:launch_gate_timeout_ms, :int, 60_000, :limits, [:global, :user],
     "how long a daemon boot waits for a launch slot before it fails as busy (the caller retries)"},
    {:janitor_log_days, :int, 7, :limits, [:global, :user],
     "var/log and var/parity entries older than this many days are deleted"},
    {:edge_cmd_timeout_ms, :int, 900_000, :limits, [:global, :user],
     "how long an edge command may run before it is killed and answered failed (the node is then free again)"},
    {:janitor_keep_releases, :int, 10, :limits, [:global, :user], "release dirs kept under var/releases"},
    {:worktree_snapshot_ms, :int, 20_000, :limits, [:global, :user],
     "how long a repo's worktree snapshot is served before a background re-read (hub worktree ops read it from memory)"},
    {:worktree_prune_enabled, :bool, true, :limits, [:global, :user],
     "run the periodic prune of merged, clean, idle polianka worktrees (writes a plan file each run)"},
    {:worktree_prune_apply, :bool, false, :limits, [:global, :user],
     "the periodic prune deletes the trees its plan lists, in place (off: dry run only, nothing is deleted; branches are kept)"},
    {:worktree_prune_idle_days, :int, 2, :limits, [:global, :user],
     "a merged, clean worktree is pruned only after its last commit and its owner session's last activity are this many days old"},
    {:worktree_prune_every_hours, :int, 24, :limits, [:global, :user], "hours between periodic prune runs"},
    {:land_wake_retry_ms, :int, 30_000, :limits, [:global, :user],
     "how long a finished land waits between wake retries while its session is busy or restarting"},
    {:land_wake_tries, :int, 60, :limits, [:global, :user],
     "wake attempts for a finished land; a result that still fails stays undelivered until the session's next hub_worktree call"}
  ]

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1)
end
