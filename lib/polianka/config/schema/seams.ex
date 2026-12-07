defmodule Polianka.Config.Schema.Seams do
  @moduledoc "Declared config keys: Test seams (`test_*`): mfas and values the test suite swaps in."
  alias Polianka.Config.Schema.Key

  @entries [
    {:test_audit_module, :module, Polianka.Root.Audit, :seams, [:test],
     "test seam: module recording audit moves of a topic (default Polianka.Root.Audit)"},
    {:test_audit_mover, :module, nil, :seams, [:test], "test seam: function replacing the audit patch mover of a root"},
    {:test_blob_store, :module, Polianka.EventStore, :seams, [:test],
     "test seam: blob store server used by blob reads and writes (default the event store)"},
    {:test_cli_hub, :module, nil, :seams, [:test], "test seam: module answering the hub side of the CLI"},
    {:test_cli_sessions, :module, Polianka.Sessions, :seams, [:test],
     "test seam: module answering the session side of the CLI"},
    {:test_edge_core, :module, nil, :seams, [:test],
     "test seam: edge link core module (default Polianka.EdgeLink.Core)"},
    {:test_event_sink, :any, nil, :seams, [:test],
     "test seam: :remote pins the event sink to the edge link path (tests of the remote edge)"},
    {:test_home_topic_create, :fun, &Polianka.Topic.create/2, :seams, [:test],
     "test seam: function that creates a topic from the home page"},
    {:test_land_check_scope_of, :fun, &Polianka.Edge.Runtime.HostDeps.scope_of/1, :seams, [:test],
     "test seam: function giving the scope (sandbox input) of the session whose land check runs"},
    {:test_land_records_store, :fun, nil, :seams, [:test],
     "test seam: function giving the records store of a topic for land requests (default the node's topic store)"},
    {:test_launch_slots, :module, nil, :seams, [:test],
     "test seam: number of concurrent jcode daemon boots allowed (default 16)"},
    {:test_native_command_sender, :module, nil, :seams, [:test],
     "test seam: function sending native commands from a topic"},
    {:test_node_apply, :fun, nil, :seams, [:test],
     "test seam: function applying a hub command on a topic node (default Polianka.Edge.Runtime.handle/1)"},
    {:test_pages_a_actions, :module, PoliankaWeb.Actions.PagesA, :seams, [:test],
     "test seam: actions module of the A pages"},
    {:test_pages_a_command, :module, nil, :seams, [:test], "test seam: function sending commands from the A pages"},
    {:test_pages_c_actions, :module, nil, :seams, [:test], "test seam: actions module of the C pages"},
    {:test_pagesb_src, :module, PoliankaWeb.Read, :seams, [:test],
     "test seam: data source module of the B pages (default PoliankaWeb.Read)"},
    {:test_pre_approval_grant, :fun, &Polianka.Broker.Glue.create_grant/1, :seams, [:test],
     "test seam: function creating a grant for a pre-approved action"},
    {:test_presence, :module, PoliankaWeb.Presence, :seams, [:test],
     "test seam: presence module (default PoliankaWeb.Presence)"},
    {:test_report_seen, :module, nil, :seams, [:test],
     "test seam: backend recording seen reports (in memory in tests)"},
    {:test_sandbox_build_caches, :module, nil, :seams, [:test], "test seam: build cache names bound into the sandbox"},
    {:test_subagent_src, :module, nil, :seams, [:test], "test seam: data source module of the subagent page"},
    {:test_topic_link_owner, :any, nil, :seams, [:test],
     "test seam: keyword [enabled:, store:, hub:] for the topic owner lookup (default: the real flag, core store, hub)"},
    {:test_upload_free, :fun, &Polianka.EventStore.Disk.free/1, :seams, [:test],
     "test seam: function reporting free disk space for uploads"},
    {:test_web_actions, :module, PoliankaWeb.Actions, :seams, [:test], "test seam: actions module of the web pages"},
    {:test_web_read, :module, PoliankaWeb.Read, :seams, [:test], "test seam: read module of the web pages"},
    {:test_access_announce, :any, {Polianka.Edge.Runtime.HostDeps, :emit, []}, :seams, [:test],
     "mfa that announces access changes"},
    {:test_selftest_notify, :any, {Polianka.Edge.Runtime.HostDeps, :manager_line, []}, :seams, [:test],
     "mfa that reports sandbox self-test results"}
  ]

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1)
end
