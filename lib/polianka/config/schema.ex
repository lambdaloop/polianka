defmodule Polianka.Config.Schema do
  @moduledoc """
  Every tunable value, declared once: name, type, default, bounds, scopes, doc and group.

  `Polianka.Config.get/2` reads through this list. A key that is not here is an error, so a new tunable
  starts by adding a line here (`mix config.docs` regenerates `docs/config.md` from it).

  Types: `:ms` / `:seconds` / `:int` (non-negative integers, `min`/`max` apply), `:bool`, `:string`, `:path`,
  `:list`, `:map`, `:module`, `:fun`, `:any`. Scopes: `:global` (code default), `:user` (the user and project
  file may set it), `:topic` (a `config.set` event on a topic may override it for that topic), `:test` (test seam, named `test_*`,
  never read from files), `:deploy` (set in config/runtime.exs only: app env, never a file or topic). A default may be a 0-arity function for values
  computed from other keys.
  """

  defmodule Key do
    @moduledoc "One declared config key."
    @enforce_keys [:name, :type, :group, :scopes, :doc]
    defstruct [:name, :type, :default, :min, :max, :group, :scopes, :doc, restart?: false]
  end

  @groups [:models, :timeouts, :intervals, :limits, :policy, :paths, :repos, :features, :seams, :misc]

  @doc "Known groups in display order."
  def groups, do: @groups

  @doc "The `%Key{}` for `name`, or nil."
  def get(name), do: Map.get(index(), name)

  @doc "All keys, in group order then by name."
  def keys do
    Enum.sort_by(Map.values(index()), fn k -> {Enum.find_index(@groups, &(&1 == k.group)), k.name} end)
  end

  defp index do
    case :persistent_term.get({__MODULE__, :index}, nil) do
      nil ->
        idx = Map.new(declared(), fn k -> {k.name, k} end)
        :persistent_term.put({__MODULE__, :index}, idx)
        idx

      idx ->
        idx
    end
  end

  defp key(name, type, default, group, scopes, doc) do
    min = if type in [:ms, :seconds, :int], do: 0
    %Key{name: name, type: type, default: default, min: min, group: group, scopes: scopes, doc: doc}
  end

  defp declared,
    do:
      declared_0() ++
        declared_1() ++ declared_2() ++ declared_3() ++ declared_4() ++ declared_5() ++ declared_6() ++ declared_7()

  defp declared_0 do
    [
      key(
        :ack_clear_ms,
        :ms,
        5000,
        :timeouts,
        [:global, :user],
        "how long a web action's acknowledgement stays on screen before it clears"
      ),
      key(
        :actions_call_timeout,
        :int,
        2_500,
        :limits,
        [:global, :user],
        "call timeout of the actions server (tests raise it under full-suite load)"
      ),
      key(
        :allow_sandbox_none,
        :bool,
        false,
        :features,
        [:global, :user],
        "roles or sessions besides the manager and roots that may run with sandbox none"
      ),
      key(
        :test_audit_module,
        :module,
        Polianka.Root.Audit,
        :seams,
        [:test],
        "test seam: module recording audit moves of a topic (default Polianka.Root.Audit)"
      ),
      key(
        :test_audit_mover,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: function replacing the audit patch mover of a root"
      ),
      key(
        :auth_refresh_ms,
        :ms,
        2_000,
        :timeouts,
        [:global, :user],
        "how long a session switch waits for the auth token refresh"
      ),
      key(
        :autologin,
        :any,
        nil,
        :misc,
        [:global, :user],
        "user name signed in automatically, skipping the login page (off when nil)"
      ),
      key(
        :backup_hours,
        :list,
        [3],
        :policy,
        [:global, :user],
        "hours of the day at which the event store makes its scheduled backup"
      ),
      key(
        :blob_gc_apply,
        :bool,
        false,
        :features,
        [:global, :user],
        "allow blob garbage collection to delete files (otherwise it only reports)"
      ),
      key(
        :blob_mirror_dir,
        :path,
        nil,
        :paths,
        [:global, :user],
        "directory mirroring blobs for backup (off when nil)"
      ),
      key(
        :test_blob_store,
        :module,
        Polianka.EventStore,
        :seams,
        [:test],
        "test seam: blob store server used by blob reads and writes (default the event store)"
      ),
      key(
        :blocklist,
        :list,
        [],
        :policy,
        [:global, :user],
        "sandbox blocklist: paths denied entirely and paths forced read-only, merged with the built-in list"
      ),
      key(
        :broker,
        :list,
        [],
        :policy,
        [:global, :user],
        "broker options (server name and emit function) for tool approvals"
      ),
      key(
        :broker_git_ms,
        :ms,
        3_000,
        :timeouts,
        [:global, :user],
        "timeout of the git calls the broker makes while applying approved changes"
      ),
      key(:test_broker_publish, :any, nil, :misc, [:test], "test seam: function replacing the broker's event publish"),
      key(:test_broker_wake, :any, nil, :misc, [:test], "test seam: function replacing the broker's session wake"),
      key(
        :bwrap,
        :any,
        nil,
        :misc,
        [:global, :user],
        "path of the bwrap binary the sandbox runs through (default bwrap on PATH)"
      ),
      key(
        :cache_dir,
        :path,
        nil,
        :paths,
        [:global, :user],
        "directory of the shared build caches handed to sandboxed builds"
      ),
      key(:capture, :bool, true, :features, [:global, :user], "run the capture server that records subcall traffic"),
      key(
        :catalog_refresh_ms,
        :ms,
        4_000,
        :timeouts,
        [:global, :user],
        "how long a model catalog request waits for a refresh before answering with the cached list"
      ),
      key(:test_cli_hub, :module, nil, :seams, [:test], "test seam: module answering the hub side of the CLI"),
      key(
        :cli_open,
        :list,
        [],
        :policy,
        [:global, :user],
        "options of the `polianka topic` commands (api module, state dir, host, wait time)"
      ),
      key(
        :test_cli_sessions,
        :module,
        Polianka.Sessions,
        :seams,
        [:test],
        "test seam: module answering the session side of the CLI"
      ),
      key(
        :convert_exe,
        :any,
        nil,
        :misc,
        [:global, :user],
        "ImageMagick convert binary used for upload previews (default convert on PATH)"
      ),
      key(
        :counters_threshold,
        :int,
        20,
        :limits,
        [:global, :user],
        "how many events in the counters window raise the alarm"
      )
    ]
  end

  defp declared_1 do
    [
      key(
        :counters_window_s,
        :seconds,
        600,
        :timeouts,
        [:global, :user],
        "length in seconds of the sliding window the counters alarm looks at"
      ),
      key(
        :dev_autocommit,
        :bool,
        true,
        :features,
        [:global, :user],
        "commit a native topic's dev worktree changes automatically"
      ),
      key(:test_disk_writer, :any, nil, :misc, [:test], "test seam: fault injection for the event store's disk writer"),
      key(
        :doc_fetch_timeout_ms,
        :ms,
        15_000,
        :timeouts,
        [:global, :user],
        "how long the web UI waits for a session to answer a doc fetch"
      ),
      key(
        :test_edge_core,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: edge link core module (default Polianka.EdgeLink.Core)"
      ),
      key(:test_edge_id, :any, nil, :misc, [:test], "test seam: edge id the jcode daemon reports"),
      key(:edge_link, :any, nil, :misc, [:deploy], "edge link settings (token, url) from config/runtime.exs"),
      key(:edge_runtime, :any, nil, :misc, [:deploy], "edge runtime settings from config/runtime.exs"),
      key(
        :effort_defaults,
        :map,
        %{"opus-5.5" => "medium", "sonnet-5.5" => "high", "haiku-5.5" => "xhigh"},
        :models,
        [:global, :user, :topic],
        "planned thinking level per model family"
      ),
      key(
        :test_event_sink,
        :any,
        nil,
        :seams,
        [:test],
        "test seam: :remote pins the event sink to the edge link path (tests of the remote edge)"
      ),
      key(
        :repos,
        :map,
        %{},
        :repos,
        [:global, :user],
        "per-repo main_branch, land_check and env_links, keyed by repo path"
      ),
      key(:egress, :bool, false, :features, [:global, :user], "let sandboxed sessions reach the network"),
      key(
        :export_dir,
        :path,
        nil,
        :paths,
        [:global, :user],
        "directory the static export view writes to (off when nil)"
      ),
      key(
        :ext_hosts,
        :map,
        %{},
        :misc,
        [:global, :user],
        "token to alias map of the external hosts allowed to connect"
      ),
      key(
        :ffmpeg,
        :string,
        "ffmpeg",
        :misc,
        [:global, :user],
        "ffmpeg binary used to derive audio and video blobs (default ffmpeg on PATH)"
      ),
      key(:fsync_dir_ms, :ms, 20_000, :timeouts, [:global, :user], "timeout of one directory fsync of the event store"),
      key(:test_fsync_sync_bin, :any, nil, :misc, [:test], "test seam: binary run instead of the directory fsync"),
      key(
        :git_kill_grace_ms,
        :ms,
        5_000,
        :timeouts,
        [:global, :user],
        "grace period before a git command holding the lock is killed"
      ),
      key(
        :git_stale_lock_s,
        :seconds,
        60,
        :timeouts,
        [:global, :user],
        "age in seconds after which a git index lock counts as stale and is removed"
      ),
      key(
        :test_home_topic_create,
        :fun,
        &Polianka.Topic.create/2,
        :seams,
        [:test],
        "test seam: function that creates a topic from the home page"
      ),
      key(
        :test_home_topic_edge,
        :any,
        nil,
        :misc,
        [:test],
        "test seam: edge a native topic from the home page starts on"
      ),
      key(
        :host_id,
        :any,
        nil,
        :misc,
        [:global, :user],
        "identifier of this host (defaults to a generated one kept for the VM)"
      ),
      key(
        :host_pull_cmd,
        :any,
        nil,
        :misc,
        [:global, :user],
        "function replacing the round trip that pulls subagent pages from a host"
      ),
      key(:inbox_human_path, :path, nil, :paths, [:global, :user], "file the human inbox reads its messages from"),
      key(:jcode_bin, :any, nil, :misc, [:global, :user], "jcode binary the runtime launches sessions with"),
      key(:harness, :any, nil, :misc, [:global], "harness implementation module (default Polianka.Harness.Jcode)"),
      key(
        :jcode_bin_check_ms,
        :ms,
        5_000,
        :timeouts,
        [:global, :user],
        "how often an idle session checks whether the jcode binary was replaced"
      ),
      key(
        :test_launch_slots,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: number of concurrent jcode daemon boots allowed (default 16)"
      )
    ]
  end

  defp declared_2 do
    [
      key(
        :live_data_dir,
        :path,
        "/nvme1/karashchukl/polianka-data",
        :paths,
        [:global, :user],
        "data directory of the live hub, used to resolve project roots"
      ),
      key(
        :live_stall_ms,
        :ms,
        nil,
        :timeouts,
        [:global, :user],
        "time without a frame after which the session page shows the stream as stalled"
      ),
      key(
        :live_text_grace_ms,
        :ms,
        nil,
        :timeouts,
        [:global, :user],
        "grace period before streamed text is replaced by the final message"
      ),
      key(
        :local_edge,
        :bool,
        false,
        :misc,
        [:global, :user],
        "in-node boot: the hub runs its own edge instead of waiting for a remote one"
      ),
      key(:locality, :any, :auto, :misc, [:global, :user], "whether this node is :local to the hub or :remote"),
      key(:max_upload_bytes, :int, 200 * 1024 * 1024, :limits, [:global, :user], "largest accepted upload in bytes"),
      key(:cmd_sweep_ms, :ms, 30_000, :intervals, [:global, :test], "command queue expiry sweep"),
      key(:parity_ms, :ms, 10_000, :intervals, [:global, :test], "command log parity tick"),
      key(:topic_idle_tick_ms, :ms, 5_000, :intervals, [:global, :test], "topic cell idle check tick"),
      key(
        :hibernate_after_ms,
        :ms,
        60_000,
        :intervals,
        [:global, :test],
        "idle time before a topic or session server hibernates"
      ),
      key(
        :warm_recent_ms,
        :ms,
        86_400_000,
        :intervals,
        [:global, :test],
        "boot warmer only warms topics written within this window"
      ),
      key(
        :topic_idle_stop_ms,
        :ms,
        1_800_000,
        :intervals,
        [:global, :test],
        "idle time before a holderless topic stops (flag topic_idle_stop)"
      ),
      key(:parity_dir, :path, "var/parity", :paths, [:global, :test], "command log parity directory"),
      key(
        :test_native_command_sender,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: function sending native commands from a topic"
      ),
      key(
        :outbox_deadline_ms,
        :ms,
        600_000,
        :timeouts,
        [:global, :user, :topic],
        "how long an outbox delivery to the edge may take before it is reported failed"
      ),
      key(
        :test_pages_a_actions,
        :module,
        PoliankaWeb.Actions.PagesA,
        :seams,
        [:test],
        "test seam: actions module of the A pages"
      ),
      key(
        :test_pages_a_command,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: function sending commands from the A pages"
      ),
      key(:test_pages_c_actions, :module, nil, :seams, [:test], "test seam: actions module of the C pages"),
      key(:test_pages_c_events, :any, nil, :misc, [:test], "test seam: function reading events for the C pages"),
      key(:test_pages_c_store_info, :any, nil, :misc, [:test], "test seam: store info shown by the C pages"),
      key(:test_pages_c_users, :any, nil, :misc, [:test], "test seam: user list shown by the C pages"),
      key(
        :test_pagesb_cmd,
        :any,
        nil,
        :misc,
        [:test],
        "test seam: function replacing the topic command round trip of the B pages"
      ),
      key(
        :test_pagesb_src,
        :module,
        PoliankaWeb.Read,
        :seams,
        [:test],
        "test seam: data source module of the B pages (default PoliankaWeb.Read)"
      ),
      key(
        :pend_confirm_ms,
        :ms,
        8_000,
        :timeouts,
        [:global, :user],
        "how long a pending message waits for confirmation before the session page flags it"
      ),
      key(:ping_every_s, :seconds, 60, :timeouts, [:global, :user], "seconds between presence pings of an open page"),
      key(
        :polianka_exec,
        :any,
        nil,
        :misc,
        [:global, :user],
        "Landlock wrapper binary for sandboxed sessions (default priv/bin/polianka-exec)"
      ),
      key(
        :test_pre_approval_grant,
        :fun,
        &Polianka.Broker.Glue.create_grant/1,
        :seams,
        [:test],
        "test seam: function creating a grant for a pre-approved action"
      ),
      key(
        :test_presence,
        :module,
        PoliankaWeb.Presence,
        :seams,
        [:test],
        "test seam: presence module (default PoliankaWeb.Presence)"
      ),
      key(
        :prompts_dir,
        :path,
        nil,
        :paths,
        [:global, :user],
        "directory of the role prompt files (built-in text when missing)"
      ),
      key(
        :test_recovery_latest_event,
        :any,
        nil,
        :misc,
        [:test],
        "test seam: function returning a topic's latest event for recovery"
      ),
      key(:report_refresh_ms, :ms, 500, :timeouts, [:global, :user], "how often an open report page refreshes"),
      key(
        :remote_edges,
        :bool,
        false,
        :misc,
        [:global, :user],
        "with local_edge on, still accept /ws/edge connections from remote edges"
      ),
      key(
        :test_report_seen,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: backend recording seen reports (in memory in tests)"
      ),
      key(
        :report_seen_ms,
        :ms,
        3000,
        :timeouts,
        [:global, :user],
        "how long a report page stays open before it counts as seen"
      )
    ]
  end

  defp declared_3 do
    [
      key(
        :require_child_sandbox,
        :bool,
        false,
        :features,
        [:global, :user],
        "refuse to start a non-manager session without a sandbox"
      ),
      key(
        :require_tool_gate,
        :bool,
        false,
        :features,
        [:global, :user],
        "refuse to start an unsandboxed session on a daemon without the session tool gate"
      ),
      key(
        :restore_model_poll_ms,
        :ms,
        200,
        :timeouts,
        [:global, :user],
        "poll interval while waiting for the model to come back after a restore"
      ),
      key(
        :restore_model_wait_ms,
        :ms,
        180_000,
        :timeouts,
        [:global, :user],
        "how long a restore waits for the session model to be restored"
      ),
      key(
        :resume_ack_ms,
        :ms,
        40_000,
        :timeouts,
        [:global, :user],
        "how long a resume waits for the edge to acknowledge"
      ),
      key(:roles, :list, [], :policy, [:global, :user], "roles this node runs (hub, edge); nil runs all"),
      key(:runtime_call_ms, :ms, nil, :timeouts, [:global, :user], "call timeout of the edge runtime"),
      key(:config_ttl_ms, :ms, 5_000, :timeouts, [:global, :user], "how long a home config.toml read is cached"),
      key(
        :sandbox,
        :bool,
        false,
        :features,
        [:global, :user],
        "default sandbox policy of a session daemon (access and worktree as repo)"
      ),
      key(
        :test_sandbox_build_caches,
        :module,
        nil,
        :seams,
        [:test],
        "test seam: build cache names bound into the sandbox"
      ),
      key(
        :sandbox_config_dir,
        :path,
        nil,
        :paths,
        [:global, :user],
        "config directory masked inside the sandbox (holds tokens)"
      ),
      key(
        :sandbox_deny_tcp,
        :any,
        nil,
        :misc,
        [:global, :user],
        "TCP ports denied inside the sandbox; [] disables the default hub ports"
      ),
      key(
        :sandbox_selftest,
        :bool,
        true,
        :features,
        [:global, :user],
        "run the sandbox self test before a sandboxed daemon is used"
      ),
      key(:search, :bool, true, :features, [:global, :user], "run the search index server"),
      key(
        :test_session_backoff_base_ms,
        :ms,
        250,
        :timeouts,
        [:test],
        "test seam: base of the session restart backoff (250 ms)"
      ),
      key(
        :test_session_connect_retry_ms,
        :ms,
        2_000,
        :timeouts,
        [:test],
        "test seam: retry delay while a session cannot connect to its daemon"
      ),
      key(
        :test_session_continue_ms,
        :ms,
        8_000,
        :timeouts,
        [:test],
        "test seam: how long a stalled turn waits before one continue message is queued"
      ),
      key(
        :test_session_errored_retry_max_ms,
        :ms,
        1_800_000,
        :timeouts,
        [:test],
        "test seam: cap of the errored-session relaunch backoff"
      ),
      key(
        :test_session_errored_retry_ms,
        :ms,
        30_000,
        :timeouts,
        [:test],
        "test seam: start of the errored-session relaunch backoff"
      ),
      key(:test_session_ev_ms, :ms, 300, :timeouts, [:test], "test seam: session event flush interval"),
      key(
        :test_session_foreign_live_ms,
        :ms,
        5_000,
        :timeouts,
        [:test],
        "test seam: how recent a foreign daemon frame must be to count as live"
      ),
      key(
        :test_session_foreign_stale_ms,
        :ms,
        120_000,
        :timeouts,
        [:test],
        "test seam: age after which a foreign daemon's session counts as stale"
      ),
      key(
        :test_session_history_timeout_ms,
        :ms,
        30_000,
        :timeouts,
        [:test],
        "test seam: timeout of a session history fetch"
      ),
      key(
        :test_session_launch_retry_ms,
        :ms,
        1_500,
        :timeouts,
        [:test],
        "test seam: retry delay after a failed daemon launch"
      ),
      key(:test_session_max_age, :any, nil, :misc, [:test], "test seam: maximum age of a session before it is retired")
    ]
  end

  defp declared_4 do
    [
      key(
        :test_session_stall_ms,
        :ms,
        120_000,
        :timeouts,
        [:test],
        "test seam: time without a frame before a turn is flagged stalled"
      ),
      key(:spike_metrics, :bool, false, :features, [:global, :user], "record the spike (latency) metrics"),
      key(:test_subagent_src, :module, nil, :seams, [:test], "test seam: data source module of the subagent page"),
      key(
        :subcall,
        :list,
        [],
        :policy,
        [:global, :user],
        "subcall options (triage model and the private jcode home settings)"
      ),
      key(
        :thread_model,
        :string,
        "claude-haiku-5-5",
        :models,
        [:global, :user, :topic],
        "model for thread titles, descriptions and thinking summaries"
      ),
      key(
        :default_session_model,
        :string,
        "claude/claude-haiku-5-5",
        :models,
        [:global, :user, :topic],
        "model of a session started without one (provider/id, Haiku 5.5 xhigh)"
      ),
      key(
        :model_prices,
        :map,
        %{
          "claude-opus-5-5" => [4, 20, 0.2],
          "claude-fable-5-2" => [8, 40, 0.2],
          "claude-fable-5-1" => [10, 50, 0.25],
          "claude-fable-5" => [10, 50, 1],
          "claude-opus-5" => [5, 25, 0.5],
          "claude-opus-4-8" => [5, 25, 0.5],
          "claude-opus-4-7" => [5, 25, 0.5],
          "claude-opus-4-6" => [5, 25, 0.5],
          "claude-opus-4-5" => [5, 25, 0.5],
          "claude-sonnet-5-5" => [2, 10, 0.1],
          "claude-sonnet-5" => [2, 10, 0.2],
          "claude-sonnet-4-6" => [3, 15, 0.3],
          "claude-sonnet-4-5" => [3, 15, 0.3],
          "claude-sonnet-4-20250514" => [3, 15, 0.3],
          "claude-haiku-5-5" => [0.1, 0.5, 0.01],
          "claude-haiku-4-5" => [1, 5, 0.1],
          "gpt-6.1-sol" => [2, 10, 0.1],
          "gpt-6-astra" => [10, 50, 1],
          "gpt-5.5" => [5, 30, 0.5],
          "gpt-5.4" => [2.5, 15, 0.25],
          "gpt-5.4-mini" => [0.75, 4.5, 0.075],
          "gpt-5.4-nano" => [0.2, 1.25, 0.02],
          "gpt-5.3-codex" => [1.75, 14, 0.175],
          "gpt-5.2" => [1.75, 14, 0.175],
          "gpt-5.2-codex" => [1.75, 14, 0.175],
          "gpt-5.1" => [1.25, 10, 0.125],
          "gpt-5.1-codex" => [1.25, 10, 0.125],
          "gpt-5" => [1.25, 10, 0.125],
          "gpt-5-mini" => [0.25, 2, 0.025],
          "gpt-5-nano" => [0.05, 0.4, 0.005]
        },
        :models,
        [:global, :user],
        "list price [input, output, cache_read] in dollars per million tokens, by model id (jcode's pricing.rs)"
      ),
      key(
        :model_catalog,
        :list,
        [
          %{provider: "anthropic", id: "claude-haiku-5-5"},
          %{provider: "openai", id: "gpt-5-mini"}
        ],
        :models,
        [:global, :user],
        "sub-call models (provider and id), priced from model_prices"
      ),
      key(
        :switch_connect_wait_ms,
        :ms,
        15_000,
        :timeouts,
        [:global, :user],
        "how long a session switch waits for the new daemon to accept connections"
      ),
      key(
        :switch_reply_ms,
        :ms,
        600,
        :timeouts,
        [:global, :user],
        "how long a session switch waits for the daemon's reply"
      ),
      key(
        :tool_deadline_ms,
        :ms,
        100_000,
        :timeouts,
        [:global, :user, :topic],
        "deadline of one tool call of a session"
      ),
      key(
        :tool_progress_ms,
        :ms,
        60_000,
        :timeouts,
        [:global, :user, :topic],
        "tool_progress heartbeat of a parked tool, ms"
      ),
      key(:test_unread_baseline, :any, nil, :misc, [:test], "test seam: fixed unread baseline timestamp"),
      key(
        :upload_dir,
        :path,
        nil,
        :paths,
        [:global, :user],
        "partial-upload directory (beside the blobs dir when nil)"
      ),
      key(
        :test_upload_free,
        :fun,
        &Polianka.EventStore.Disk.free/1,
        :seams,
        [:test],
        "test seam: function reporting free disk space for uploads"
      ),
      key(
        :user_jcode_home,
        :any,
        nil,
        :misc,
        [:global, :user],
        "the user's own jcode home, read for models and auth (default ~/.jcode)"
      ),
      key(:view_base_url, :string, "http://127.0.0.1:8442", :misc, [:global, :user], "base URL used in view-only links")
    ]
  end

  defp declared_7 do
    [
      key(
        :edge_link_retry_ms,
        :ms,
        1_000,
        :timeouts,
        [:global, :user],
        "edge link: first retry delay when its policy cannot be loaded (doubles up to edge_link_retry_max_ms)"
      ),
      key(
        :edge_link_retry_max_ms,
        :ms,
        30_000,
        :timeouts,
        [:global, :user],
        "edge link: longest delay between policy load retries"
      ),
      key(:warm_topics, :bool, true, :features, [:global, :user], "warm recently written topics at boot"),
      key(:watch_guards, :any, nil, :misc, [:global, :user], "guard settings of the watch commands by guard name"),
      key(
        :watch_restore_retry_ms,
        :ms,
        2_000,
        :timeouts,
        [:global, :user],
        "base delay between retries when restoring a watch"
      ),
      key(
        :test_web_actions,
        :module,
        PoliankaWeb.Actions,
        :seams,
        [:test],
        "test seam: actions module of the web pages"
      ),
      key(:test_web_read, :module, PoliankaWeb.Read, :seams, [:test], "test seam: read module of the web pages"),
      key(
        :web_view_after_s,
        :seconds,
        60,
        :timeouts,
        [:global, :user],
        "seconds an open page must stay to count as viewing a topic"
      ),
      key(:worktree_root, :path, nil, :paths, [:global, :user], "directory new worktrees are created under"),
      key(:worktree_spares, :int, 4, :limits, [:global, :user], "how many spare worktrees a repo keeps ready"),
      key(
        :worktree_spares_cap,
        :int,
        8,
        :limits,
        [:global, :user],
        "most spare worktrees a repo may hold including taken and recycled ones"
      ),
      key(
        :data_dir,
        :path,
        fn -> Path.expand("var/data") end,
        :paths,
        [:global, :user],
        "root of the node's data (core.db, backups, settings)"
      ),
      key(
        :backup_dir,
        :path,
        fn -> Path.join(Polianka.Config.get(:data_dir), "backups") end,
        :paths,
        [:global, :user],
        "directory the event store writes its backups to (default <data_dir>/backups)"
      ),
      key(
        :segments_dir,
        :path,
        fn -> Path.join(Polianka.Config.get(:backup_dir), "segments") end,
        :paths,
        [:global, :user],
        "directory of the sealed event segments kept for backup (default <backup_dir>/segments)"
      ),
      key(
        :janitor_tmp_days,
        :int,
        7,
        :limits,
        [:global, :user],
        "var/tmp entries older than this many days are deleted"
      ),
      key(
        :janitor_log_days,
        :int,
        7,
        :limits,
        [:global, :user],
        "var/log and var/parity entries older than this many days are deleted"
      ),
      key(:janitor_keep_releases, :int, 10, :limits, [:global, :user], "release dirs kept under var/releases")
    ]
  end

  defp declared_6 do
    [
      key(
        :session_busy_retry_ms,
        :ms,
        3_000,
        :timeouts,
        [:global, :user],
        "how often a session retries a message while jcode reports its agent busy"
      ),
      key(
        :root_stale_ms,
        :ms,
        600_000,
        :timeouts,
        [:global, :user],
        "how long a down root release watch may stay stale before the topic is marked stale"
      ),
      key(
        :backup_seg_stale_ms,
        :ms,
        600_000,
        :timeouts,
        [:global, :user],
        "how old the last segment export may be before the backup status shows it stale"
      ),
      key(
        :singleton_call_ms,
        :ms,
        10_000,
        :timeouts,
        [:global, :user],
        "GenServer call timeout of the worktree, persist and build-slot singletons"
      ),
      key(:tables_call_ms, :ms, 5_000, :timeouts, [:global, :user], "call timeout of the topic tables server"),
      key(:git_default_ms, :ms, 30_000, :timeouts, [:global, :user], "default timeout of one git command"),
      key(:store_call_ms, :ms, 5_000, :timeouts, [:global, :user], "default call timeout of the event store"),
      key(
        :store_stale_ms,
        :ms,
        30_000,
        :timeouts,
        [:global, :user],
        "event store: age after which a held open is stale"
      ),
      key(:store_open_retry_ms, :ms, 1_000, :timeouts, [:global, :user], "event store: delay between open retries"),
      key(:topic_call_ms, :ms, 10_000, :timeouts, [:global, :user], "default call timeout of a topic server"),
      key(:subcall_default_ms, :ms, 20_000, :timeouts, [:global, :user], "subcall timeout when the request names none"),
      key(:subcall_max_ms, :ms, 30_000, :timeouts, [:global, :user], "upper bound for a subcall timeout"),
      key(:dirty_stale_ms, :ms, 30_000, :timeouts, [:global, :user], "worktree dirty cache max age"),
      key(:parity_stale_ms, :ms, 600_000, :timeouts, [:global, :user], "parity run age after which it counts as stale"),
      key(
        :triage_stale_ms,
        :ms,
        43_200_000,
        :timeouts,
        [:global, :user],
        "intent age after which triage marks it stale"
      ),
      key(:sidebar_retry_ms, :ms, 2_000, :timeouts, [:global, :user], "sidebar reload retry delay"),
      key(:root_retry_ms, :ms, 5_000, :timeouts, [:global, :user], "root server resubscribe and flush retry delay"),
      key(:render_timeout_ms, :ms, 20_000, :timeouts, [:global, :user], "export render timeout"),
      key(:repo_admin_ms, :ms, 60_000, :timeouts, [:global, :user], "worktree repo admin command timeout"),
      key(:repo_checkout_ms, :ms, 600_000, :timeouts, [:global, :user], "worktree checkout timeout"),
      key(
        :land_check_caller_ms,
        :ms,
        120_000,
        :timeouts,
        [:global, :user],
        "timeout of a land check given by the caller"
      ),
      key(:land_check_repo_ms, :ms, 3_600_000, :timeouts, [:global, :user], "timeout of the repo's own land check"),
      key(:watch_hub_ms, :ms, 15_000, :timeouts, [:global, :user], "watch hub call timeout"),
      key(:egress_head_ms, :ms, 15_000, :timeouts, [:global, :user], "egress connection head timeout")
    ]
  end

  defp declared_5 do
    [
      key(
        :latency_probe,
        :bool,
        true,
        :features,
        [:global, :user],
        "stamp each event's trip through the pipeline for the latency probe"
      ),
      key(:runtime_dir, :path, nil, :paths, [:global, :user], "socket dir of the local adapters"),
      key(
        :test_access_announce,
        :any,
        {Polianka.Edge.Runtime.HostDeps, :emit, []},
        :seams,
        [:test],
        "mfa that announces access changes"
      ),
      key(
        :test_selftest_notify,
        :any,
        {Polianka.Edge.Runtime.HostDeps, :manager_line, []},
        :seams,
        [:test],
        "mfa that reports sandbox self-test results"
      )
    ]
  end
end
