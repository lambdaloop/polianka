# Spec §4.2: not ported. Read by `mix polianka.gen`.
# Event types: 22 catalogued types had 0 rows in hub.db (copy of 2026-11-21 19:56).
# Five of them are kept because they are rare failure/undo paths, not unused
# features: replay_gap, command.expired, session.unarchived, topic.unarchived,
# blob.available.
%{
  events: ~w(
    autonomy.changed doc.edited inbox.triage mode.changed
    explore.idea explore.thread explore.cycle build.task treevee.event
    diff.alarm studio.turn claim.changed session.intervention
    hub.global_hold topic.rehosted commit.reverted approval.delegated
  ),
  # Ops of features §4.2 removes (claims, explore, skills, storage, treevee, pause).
  ops: ~w(
    claim release explore_ctl skill_adopt skill_resolve skill_write
    storage_scan storage_delete_local treevee_new pause pause_all
  ),
  # Agent tools §4.2 removes; the tool tables in phases 1-2 skip these.
  tools: ~w(
    hub_rule hub_result_update hub_action_cancel drift_flag drift_clear
    hub_treevee hub_idea hub_thread hub_cycle propose_skill inbox_triage inbox_view
  ),
  definitions: []
}
