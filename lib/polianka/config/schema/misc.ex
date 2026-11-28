defmodule Polianka.Config.Schema.Misc do
  @moduledoc "Declared config keys: Keys that belong to no other group."
  alias Polianka.Config.Schema.Key

  @entries [
    {:autologin, :any, nil, :misc, [:global, :user],
     "user name signed in automatically, skipping the login page (off when nil)"},
    {:test_broker_publish, :any, nil, :misc, [:test], "test seam: function replacing the broker's event publish"},
    {:test_broker_wake, :any, nil, :misc, [:test], "test seam: function replacing the broker's session wake"},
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
    {:local_edge, :bool, false, :misc, [:global, :user],
     "in-node boot: the hub runs its own edge instead of waiting for a remote one"},
    {:locality, :any, :auto, :misc, [:global, :user], "whether this node is :local to the hub or :remote"},
    {:test_pages_c_events, :any, nil, :misc, [:test], "test seam: function reading events for the C pages"},
    {:test_pages_c_store_info, :any, nil, :misc, [:test], "test seam: store info shown by the C pages"},
    {:test_pages_c_users, :any, nil, :misc, [:test], "test seam: user list shown by the C pages"},
    {:test_pagesb_cmd, :any, nil, :misc, [:test],
     "test seam: function replacing the topic command round trip of the B pages"},
    {:polianka_exec, :any, nil, :misc, [:global, :user],
     "Landlock wrapper binary for sandboxed sessions (default priv/bin/polianka-exec)"},
    {:test_recovery_latest_event, :any, nil, :misc, [:test],
     "test seam: function returning a topic's latest event for recovery"},
    {:remote_edges, :bool, false, :misc, [:global, :user],
     "with local_edge on, still accept /ws/edge connections from remote edges"},
    {:sandbox_deny_tcp, :any, nil, :misc, [:global, :user],
     "TCP ports denied inside the sandbox; [] disables the default hub ports"},
    {:test_session_max_age, :any, nil, :misc, [:test], "test seam: maximum age of a session before it is retired"},
    {:test_unread_baseline, :any, nil, :misc, [:test], "test seam: fixed unread baseline timestamp"},
    {:user_jcode_home, :any, nil, :misc, [:global, :user],
     "the user's own jcode home, read for models and auth (default ~/.jcode)"},
    {:view_base_url, :string, "http://127.0.0.1:8442", :misc, [:global, :user], "base URL used in view-only links"},
    {:watch_guards, :any, nil, :misc, [:global, :user], "guard settings of the watch commands by guard name"}
  ]

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1)
end
