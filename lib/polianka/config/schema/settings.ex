defmodule Polianka.Config.Schema.Settings do
  @moduledoc "Declared config keys: Models, features, paths and repos."
  alias Polianka.Config.Schema.Key

  @entries [
    {:access_floor, :list, nil, :paths, [:global, :user],
     "hard floor of broker requests: paths nobody may delete, upload or run in (built-in list when nil)"},
    {:allow_sandbox_none, :bool, false, :features, [:global, :user],
     "roles or sessions besides the manager and roots that may run with sandbox none"},
    {:approval_mode_default, :string, "manager_all", :features, [:global, :user],
     "approval mode of a topic with no setting: manager_all, manager_routine_lili_irreversible or human_all"},
    {:blob_gc_apply, :bool, false, :features, [:global, :user],
     "allow blob garbage collection to delete files (otherwise it only reports)"},
    {:blob_mirror_dir, :path, nil, :paths, [:global, :user], "directory mirroring blobs for backup (off when nil)"},
    {:cache_dir, :path, nil, :paths, [:global, :user],
     "directory of the shared build caches handed to sandboxed builds"},
    {:capture, :bool, true, :features, [:global, :user], "run the capture server that records subcall traffic"},
    {:dev_autocommit, :bool, true, :features, [:global, :user],
     "commit a native topic's dev worktree changes automatically"},
    {:effort_defaults, :map, %{"opus-5.5" => "medium", "sonnet-5.5" => "high", "haiku-5.5" => "xhigh"}, :models,
     [:global, :user, :topic], "planned thinking level per model family"},
    {:repos, :map, %{}, :repos, [:global, :user], "per-repo main_branch, land_check and env_links, keyed by repo path"},
    {:egress, :bool, false, :features, [:global, :user], "let sandboxed sessions reach the network"},
    {:export_dir, :path, nil, :paths, [:global, :user], "directory the static export view writes to (off when nil)"},
    {:inbox_human_path, :path, nil, :paths, [:global, :user], "file the human inbox reads its messages from"},
    {:live_data_dir, :path, "/nvme1/karashchukl/polianka-data", :paths, [:global, :user],
     "data directory of the live hub, used to resolve project roots"},
    {:parity_dir, :path, "var/parity", :paths, [:global, :test], "command log parity directory"},
    {:prompts_dir, :path, nil, :paths, [:global, :user],
     "directory of the role prompt files (built-in text when missing)"},
    {:require_child_sandbox, :bool, false, :features, [:global, :user],
     "refuse to start a non-manager session without a sandbox"},
    {:require_tool_gate, :bool, false, :features, [:global, :user],
     "refuse to start an unsandboxed session on a daemon without the session tool gate"},
    {:sandbox, :bool, false, :features, [:global, :user],
     "default sandbox policy of a session daemon (access and worktree as repo)"},
    {:sandbox_config_dir, :path, nil, :paths, [:global, :user],
     "config directory masked inside the sandbox (holds tokens)"},
    {:sandbox_selftest, :bool, true, :features, [:global, :user],
     "run the sandbox self test before a sandboxed daemon is used"},
    {:search, :bool, true, :features, [:global, :user], "run the search index server"},
    {:spike_metrics, :bool, false, :features, [:global, :user], "record the spike (latency) metrics"},
    {:thread_model, :string, "claude-haiku-5-5", :models, [:global, :user, :topic],
     "model for thread titles, descriptions and thinking summaries"},
    {:default_session_model, :string, "claude/claude-haiku-5-5", :models, [:global, :user, :topic],
     "model of a session started without one (provider/id, Haiku 5.5 xhigh)"},
    {:model_prices, :map,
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
     }, :models, [:global, :user],
     "list price [input, output, cache_read] in dollars per million tokens, by model id (jcode's pricing.rs)"},
    {:model_catalog, :list, [%{provider: "anthropic", id: "claude-haiku-5-5"}, %{provider: "openai", id: "gpt-5-mini"}],
     :models, [:global, :user], "sub-call models (provider and id), priced from model_prices"},
    {:upload_dir, :path, nil, :paths, [:global, :user], "partial-upload directory (beside the blobs dir when nil)"},
    {:warm_topics, :bool, true, :features, [:global, :user], "warm recently written topics at boot"},
    {:worktree_root, :path, nil, :paths, [:global, :user], "directory new worktrees are created under"},
    {:latency_probe, :bool, true, :features, [:global, :user],
     "stamp each event's trip through the pipeline for the latency probe"},
    {:runtime_dir, :path, nil, :paths, [:global, :user], "socket dir of the local adapters"}
  ]

  @doc "The `%Key{}` declarations of this module."
  def keys, do: Enum.map(@entries, &Key.new/1) ++ computed()

  # defaults computed from other keys cannot live in a module attribute
  defp computed,
    do: [
      Key.new(
        :data_dir,
        :path,
        fn -> Path.expand("var/data") end,
        :paths,
        [:global, :user],
        "root of the node's data (core.db, backups, settings)"
      ),
      Key.new(
        :backup_dir,
        :path,
        fn -> Path.join(Polianka.Config.get(:data_dir), "backups") end,
        :paths,
        [:global, :user],
        "directory the event store writes its backups to (default <data_dir>/backups)"
      ),
      Key.new(
        :segments_dir,
        :path,
        fn -> Path.join(Polianka.Config.get(:backup_dir), "segments") end,
        :paths,
        [:global, :user],
        "directory of the sealed event segments kept for backup (default <backup_dir>/segments)"
      )
    ]
end
