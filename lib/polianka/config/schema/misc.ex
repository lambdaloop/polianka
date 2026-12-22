defmodule Polianka.Config.Schema.Misc do
  @moduledoc "Declared config keys: Keys that belong to no other group."
  alias Polianka.Config.Schema.Key

  @entries [
    {:autologin, :any, nil, :misc, [:global, :user],
     "user name signed in automatically, skipping the login page (off when nil)"},
    {:test_broker_publish, :any, nil, :misc, [:test], "test seam: function replacing the broker's event publish"},
    {:test_broker_wake, :any, nil, :misc, [:test], "test seam: function replacing the broker's session wake"},
    {:test_broker_manager_line, :any, nil, :misc, [:test],
     "test seam: function (session, text) replacing the line the broker sends the topic's manager for a land event"},
    {:test_broker_ctx, :any, nil, :misc, [:test],
     "test seam: function of a session id returning its scratch dirs, temp dirs (`:temp_dirs`), private tmp and topic folders for broker checks"},
    {:bwrap, :any, nil, :misc, [:global, :user],
     "path of the bwrap binary the sandbox runs through (default bwrap on PATH)"},
    {:convert_exe, :any, nil, :misc, [:global, :user],
     "ImageMagick convert binary used for upload previews (default convert on PATH)"},
    {:test_disk_writer, :any, nil, :misc, [:test], "test seam: fault injection for the event store's disk writer"},
    {:test_topic_folder_delay_ms, :any, nil, :misc, [:test],
     "test seam: ms a tool context's topic folder lookup sleeps (a slow disk)"},
    {:test_tool_prep_delay_ms, :any, nil, :misc, [:test],
     "test seam: ms a tool call's attachment reads stall for (a slow disk)"},
    {:test_edge_id, :any, nil, :misc, [:test], "test seam: edge id the jcode daemon reports"},
    {:edge_link, :any, nil, :misc, [:deploy], "edge link settings (token, url) from config/runtime.exs"},
    {:edge_runtime, :any, nil, :misc, [:deploy], "edge runtime settings from config/runtime.exs"},
    {:topic_node, :any, nil, :misc, [:deploy], "topic node settings (id, edge, hub url) from config/runtime.exs"},
    {:test_hub_state_db, :any, nil, :misc, [:test],
     "test seam: the hub edge_state.db a topic node imports hub-era session state from (default <topics_dir>/../edge_state.db)"},
    {:land_auto_restamp, :bool, true, :misc, [:global, :user],
     "when an own-branch land finds main moved, rebase the branch (clean rebase only), re-run the gate and land again with no human step"},
    {:blob_backfill, :bool, true, :misc, [:global, :user],
     "at boot, copy blobs only a topic node store holds into the hub store (off in tests: it reads the host's topic folders)"},
    {:persist_fsync, :bool, true, :misc, [:global, :user],
     "edge_state.db: fsync every commit (synchronous=FULL); off (tests) = synchronous=NORMAL, a commit may be lost on an OS crash"},
    {:store_stop_strays, :bool, true, :misc, [:global, :user],
     "event store: at open, SIGTERM a stray of ours (agent ipython kernel, sqlite3, a scripts/ python) holding the file's lock"},
    {:ext_hosts, :map, %{}, :misc, [:global, :user], "token to alias map of the external hosts allowed to connect"},
    {:ffmpeg, :string, "ffmpeg", :misc, [:global, :user],
     "ffmpeg binary used to derive audio and video blobs (default ffmpeg on PATH)"},
    {:test_fsync_sync_bin, :any, nil, :misc, [:test], "test seam: binary run instead of the directory fsync"},
    {:test_home_topic_edge, :any, nil, :misc, [:test], "test seam: edge a native topic from the home page starts on"},
    {:host_id, :any, nil, :misc, [:global, :user],
     "identifier of this host (defaults to a generated one kept for the VM)"},
    {:host_pull_cmd, :any, nil, :misc, [:global, :user],
     "function replacing the round trip that pulls subagent pages from a host"},
    {:jcode_bin, :any, nil, :misc, [:global, :user], "jcode binary the runtime launches sessions with"},
    {:harness, :any, nil, :misc, [:global], "harness implementation module (default Polianka.Harness.Jcode)"},
    {:locality, :any, :auto, :misc, [:global, :user], "whether this node is :local to the hub or :remote"},
    {:test_pages_c_events, :any, nil, :misc, [:test], "test seam: function reading events for the digest query"},
    {:test_pagesb_cmd, :any, nil, :misc, [:test],
     "test seam: function replacing the topic command round trip of the B pages"},
    {:topic_link_enabled, :bool, false, :misc, [:global],
     "serve /ws/topic: topic nodes link here and the hub keeps their replica (off until `polianka migrate node-setup` turns it on)"},
    {:records_monitor_ms, :ms, 60_000, :misc, [:global, :user],
     "records monitors (c15 s2): how often the hub runs every monitor check (the /monitors page)"},
    {:remote_edges, :bool, false, :misc, [:global, :user],
     "let a paired remote edge create topics over /ws/edge (POLIANKA_REMOTE_EDGES=1)"},
    {:sandbox_extra_rw, :list, Polianka.Sandbox.Standard.defaults(), :paths, [:global, :user],
     "the standard writable set of every sandboxed session (toolchain and download caches): absolute paths or ~/..., missing dirs skipped, credential files inside stay read-only; a set value replaces the default, [] turns it off"},
    {:test_session_max_age, :any, nil, :misc, [:test], "test seam: maximum age of a session before it is retired"},
    {:test_unread_baseline, :any, nil, :misc, [:test], "test seam: fixed unread baseline timestamp"},
    {:user_jcode_home, :any, nil, :misc, [:global, :user],
     "the user's own jcode home, read for models and auth (default ~/.jcode)"},
    {:view_base_url, :string, &__MODULE__.default_view_base_url/0, :misc, [:global, :user],
     "base URL used in view-only links (default http://127.0.0.1:<the hub's port>)"},
    {:watch_guards, :any, nil, :misc, [:global, :user], "guard settings of the watch commands by guard name"}
  ]

  @doc "http://127.0.0.1:<port of the endpoint>, 8452 when the endpoint has no port configured."
  def default_view_base_url do
    ep = Polianka.Config.module_opts(PoliankaWeb.Endpoint)
    port = get_in(ep, [:http, :port]) || get_in(ep, [:https, :port]) || 8452
    "http://127.0.0.1:#{port}"
  end

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1)
end
