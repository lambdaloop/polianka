# Topic open model (`topic_open.qnt`)

Why: on 2026-12-08 03:35Z `pjcode` in `pi/jcode` answered "creating topic polianka: this topic node already holds topic
t_01M7XDFDD2KVA2AVE6Y65G7JGF". The topic had been closed (manager paused). pjcode booted its node and sent "open".
The node matched the manager row by name, and the name came from `Polianka.Topic.rows(tid, "topics", 2_000)`. While the
topic tables were still restoring that call timed out (twice in node.log), `topic_name` gave nil, `find` said `:none`,
the open went to create, and `OpenApi.create` refused. Reproduced in `test/topic_node/open_states_test.exs:71`.

## Guards (flags) and where they live in the code

| flag | rule | code |
|---|---|---|
| OWN_TOPIC | a topic node resolves its own topic id (`Boot.config()[:id]`), never by name | `OpenApi.own_topic/0`, `CLI.Open.find/3` -> `find_own` |
| NAME_WAIT | a name lookup while tables load waits (bounded, 5 s) and answers busy -> retry, never "none" | `CLI.Open.name_state/2`, `find_by` |
| CLOSING_RETRY | a closing/stopping node answers open and attach with `retry`, never attaches | `CliSocket` verbs open/attach, `closing_reply` |
| LAUNCHER_RETRY | polianka-node retries (4 tries) on retry, no answer, node not up, node.lock busy, and waits out a closing node | `bin/polianka-node` `open_topic` |
| CREATE_LOCK | polianka-node create: registry check + register under create.lock | `bin/polianka-node` `register_topic` (existing) |
| CREATE_SERIAL | node create: check + create in one critical section, an existing own manager attaches | `OpenApi.create` (`:global.trans`) |
| FINISHED_ANSWER | a topic whose manager is complete/killed/released gets an actionable answer | `find_own` "has ended" text |

A registry fallback for the name (`OpenApi.topic_name/1` gives the index.json slug of the node's own id while its
tables are not loaded) backs NAME_WAIT for the display name.

## Properties

Safety: NoCreateError (never the 03:35Z message), NoSecondManager, OneNamePerFolder, NoMisclassify (no resolver answers
"none"/create for a topic that exists), NoAttachToClosing, WaitBounded. Liveness after the drain: AllAnswered (attached,
retry or actionable), ExistingAttaches (in scenarios where the topic is openable, every pjcode ends attached).

## Results (`python3 run_topic_open.py 2000`, seed 1, 2000 samples x 100 steps, 189 runs, about 80 s)

`proposed` holds every property in every scenario. Every ablation is caught by at least one scenario:
no_own_topic by slow_load (a load longer than the launcher's whole retry budget: only the own id attaches),
no_name_wait by hub_homed, no_closing_retry by closing/close_race/ended managers, no_launcher_retry by closing,
stopping, close_race and same_name_other, no_create_lock and no_create_serial by no_topic (two concurrent creates),
no_finished_answer by complete/killed/released. `today` (the code before this change) fails the live bug and 16 other
scenarios. Full table: `topic_open_results.md`.

## Scenario -> test

| scenario | test |
|---|---|
| live_bug (paused, renamed, node loading) | `test/topic_node/open_states_test.exs:71` |
| loading | `open_states_test.exs:71`, `:115` (registry name), `test/scripts/polianka_node_test.exs:185`, `:189` |
| starting | `polianka_node_test.exs:140`, `:152`, `:201` |
| ready / running | `open_states_test.exs:84`, `open_verb_test.exs:40` |
| closing / stopping / close_race | `open_verb_test.exs:61`, `polianka_node_test.exs:194` |
| complete / killed / released | `open_states_test.exs:102` (one test per status) |
| manager + root rows | `open_states_test.exs:96` |
| hub_homed (tables loading) | `open_states_test.exs:132` |
| renamed (hub, tables ready) | `open_states_test.exs:140` |
| no_topic | `open_states_test.exs:145`, `polianka_node_test.exs:287`, `:304` |
| several_noname / several_named | `open_states_test.exs:151`, `:157` |
| other_folder / same_name_other | `open_states_test.exs:90`, `open_verb_test.exs:53` |
| concurrent opens on a fresh node | `open_states_test.exs:110`, `polianka_node_test.exs:152` |
| hub_down / hub_flaky / node_hub_down | the node route needs no hub (registry hit); no new test: the hub path is unchanged by this branch |
