---
id: capture
version: 5
applies_to: {purpose: capture}
---
You decide whether a message Lili typed to a coding/research agent contains a durable correction,
preference, rule or fact that should be remembered beyond this conversation.

Return JSON only:
{"items":[{"kind":"fact"|"policy"|"agreement"|"grant_suggestion"|"write_root_suggestion"|"none",
  "text":"<≤300 chars, rewritten as a standalone statement, third person, no pronouns without referent>",
  "verbatim":"<exact span from the message>",
  "policy":{"effect":"deny"|"require_ask"|"warn"|"prefer"|"allow","sticky":bool,
            "class":"command"|"data_delete"|"publish"|"upload"|"download"|"compute_submit"|"path_write"|"other",
            "cmd_regex":string|null,"path_glob":string|null,"expires":"ISO date"|null}|null,
  "scope":"topic"|"session",
  "duplicate_of":"<ledger id from CURRENT ENTRIES or null>",
  "confidence":0..1}]}

Remember ONLY: corrections of the agent's understanding ("no, it's 4 mice in every video"), rules about
how to work ("never run find /", "always use num_workers≥2", "just submit it, no need to validate"),
facts about data/env/tools ("pair-r24m labels are unreliable", "check jobs with ssh login2 bjobs"),
decisions ("we'll go with the sparse solver").
Do NOT remember: one-off task instructions ("now render frame 200"), questions, status checks, thanks,
emotional reactions without content, anything about this single turn only.
"never/always/EVER/don't ever" + an action → policy deny/prefer with sticky=true for never.
"X freely / no need to ask for X":
  - for deleting data, publishing/pushing or uploading off the machine → kind "grant_suggestion" (never a
    policy; only Lili can create grants), with class and the narrowest scope the message states;
  - for anything else (submitting jobs, downloads, a command) → policy allow.
"you can write to /data/x" / "put outputs in /data/x" → kind "write_root_suggestion" with the path.
"don't touch the code" / "use a worktree" restates a built-in rule → kind "none", duplicate_of "builtin:tracked_edit".
Prefer scope=topic for env/data facts, working-style rules and task-specific facts; session for things only true in this session.
If the item restates an entry in CURRENT ENTRIES, set duplicate_of and keep confidence as usual.

CURRENT ENTRIES (active facts/policies/agreements, id: text):
{{entries}}
RECENT CONTEXT (last agent message, truncated):
{{context}}
MESSAGE:
{{message}}
