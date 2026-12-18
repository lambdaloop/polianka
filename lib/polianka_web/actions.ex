defmodule PoliankaWeb.Actions do
  @moduledoc """
  Write side of the LiveView hub (docs/phase3.md, lane L3d). Each action maps to a topic command
  (same ops/args as the Python hub's web handlers) and returns `{:ok, command_id} | {:error, reason}`.
  Commands are recorded with `actor: "human"`, `via: "web"`. `idem_key:` dedups retried clicks.

  Errors: `:not_found`, `:offline_node` (non-queueable op while the node is offline), `:timeout`, `{:bad_arg, msg}`.
  """
  @type cmd_result :: {:ok, String.t()} | {:error, term}

  # Session-level actions: send, abort, answer an ask, model, complete, resume, archive and delete.
  defdelegate send(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate abort(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate answer_ask(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate pick_choice(a1, a2, a3, a4 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate pick_version(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate edit_brief(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate rename_session(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate undo_session_rename(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate set_model(a1, a2, a3, a4 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate complete(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate adopt(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate resume(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate await_resume(a1, a2, a3), to: PoliankaWeb.Actions.Sessions
  defdelegate kill(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate reopen(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate reject_proposal(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate defer_proposal(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate archive(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate unarchive(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions
  defdelegate delete_session(a1, a2 \\ []), to: PoliankaWeb.Actions.Sessions

  # Result rejection, ledger confirmation and watch checks.
  defdelegate reject_result(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Recovery
  defdelegate confirm_ledger(a1, a2 \\ []), to: PoliankaWeb.Actions.Recovery
  defdelegate check_watch(a1, a2 \\ []), to: PoliankaWeb.Actions.Recovery
  defdelegate list_models(a1, a2, a3, a4 \\ nil), to: PoliankaWeb.Actions.Recovery

  # The jobs dialog: tail a job log, stop a job.
  defdelegate job_tail(a1, a2, a3 \\ 40, a4 \\ []), to: PoliankaWeb.Actions.Jobs
  defdelegate tail_file(a1, a2), to: PoliankaWeb.Actions.Jobs
  defdelegate job_stop(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Jobs
  defdelegate await_cmd(a1, a2, a3), to: PoliankaWeb.Actions.Jobs

  # Topic-level write ops: pause, hold, autonomy, delegation, settings, spawn.
  defdelegate pause(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate clear_queue(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate send_now(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate compact(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate handoff(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate set_autonomy(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate set_topic_autonomy(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate hold(a1), to: PoliankaWeb.Actions.Topics
  defdelegate hold(a1, a2), to: PoliankaWeb.Actions.Topics
  defdelegate pause_all(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate stop_all(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate archive_topic(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate relaunch_root(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate relaunch_stale(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate close_topic(a1, a2 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate topic_settings(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate set_delegation(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate set_project_roots(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate delegate(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate spawn(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics
  defdelegate review_result(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Topics

  # Results, assumptions, ledger, watches and the inbox.
  defdelegate accept_result(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate request_review(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate withdraw_ask(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate keep_assumption(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate override_assumption(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate supersede_ledger(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate ledger_status(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate revoke_policy(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate reset_guard(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate resolve_intent(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate add_ledger(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate remove_watch(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate edit_watch(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate continue_inbox(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate dismiss_inbox(a1, a2 \\ []), to: PoliankaWeb.Actions.Review
  defdelegate snooze_inbox(a1, a2 \\ []), to: PoliankaWeb.Actions.Review

  # Access, grants, command resend, replay and topic rename.
  defdelegate set_access(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate set_settings(a1, a2, a3, a4 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate allow_grant(a1, a2, a3, a4, a5 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate allow_all_actions(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate create_grant(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate resend_command(a1, a2 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate retry_command(a1, a2 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate replay_actor(a1), to: PoliankaWeb.Actions.Admin
  defdelegate rename_topic(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate undo_rename_preview(a1, a2 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate undo_rename(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_merge_preview(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_move_preview(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_merge(a1, a2, a3, a4 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_merge_undo(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_move(a1, a2, a3, a4 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_move_undo(a1, a2 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_registry_follow(a1, a2 \\ []), to: PoliankaWeb.Actions.Admin
  defdelegate topic_move_browse(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.TopicMove, as: :browse
  defdelegate topic_move_request(a1, a2, a3, a4 \\ []), to: PoliankaWeb.Actions.TopicMove, as: :request
  defdelegate topic_merges(a1, a2 \\ []), to: PoliankaWeb.Actions.TopicMove, as: :merges

  # Hub pages lane: pairing, workstations, presence.
  defdelegate decide_pair(a1, a2), to: PoliankaWeb.Actions.Hub
  defdelegate add_workstation(a1), to: PoliankaWeb.Actions.Hub
  defdelegate revoke_workstation(a1), to: PoliankaWeb.Actions.Hub
  defdelegate set_presence(a1, a2, a3 \\ []), to: PoliankaWeb.Actions.Hub
  defdelegate unarchive_topic(a1, a2 \\ []), to: PoliankaWeb.Actions.Hub
end
