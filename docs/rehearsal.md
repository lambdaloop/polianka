# Copy-topic rehearsal (real model)

Runs on the live 8442 node after the host wiring and manager adoption land.
Nothing live switches. Lili is asked before the polianka topic moves.

## Setup
1. Scratch topic `rehearsal-<stamp>` with its own folder under `var/rehearsal/`, a
   small git repo and `.pi/hub.json` pointing at the hub.
2. The node launches the TS root through rpc (`setsid`, outside any agent sandbox),
   using the real model (Claude, set explicitly).
3. The TS root gets one manager turn ("say hello, post a one-line note").

## Switch
4. `Polianka.Adopt.to_elixir(folder, slug)` through rpc: waits for idle, stops the
   TS root and adopts the manager and children (same jcode session ids and homes).
5. Topic routing goes to the edge (`topic.hello` with native).

## Checklist (each step is a pass/fail row in `var/rehearsal/<stamp>/result.json`)
| # | Check | Pass when |
|---|---|---|
| 1 | Manager answers a hub prompt | text reply in the transcript within 60 s |
| 2 | Manager keeps its history | jcode session id unchanged and the earlier turn visible |
| 3 | hub_spawn of a worker | worker session live; its first turn ends |
| 4 | Ask and answer | worker hub_ask is answered from the web; the worker sees the answer |
| 5 | hub_watch | a watch registers and its wake arrives |
| 6 | hub_action dry run | the action runs once (no restart actions) and the outcome card appears |
| 7 | Background task across a node restart | `sleep 90` bg task started, node restarted, result wake arrives |
| 8 | Complete the worker | session.completed; hub shows it finished |
| 9 | Page check | playwright: transcript, cards, jobs, no overlaps, no broken images |
| 10 | Back to TS | `Polianka.Adopt.to_ts`: TS root relaunched; a prompt reaches it; same session id |

## Cleanup
Archive the scratch topic and stop its daemons (exact pid and environment match only).
