# Quint models of the records system

- `recs.qnt`: the records design (wanted/seen records, owners, reconcilers, requests, wakes) with its faults,
  safety and liveness properties. `migrate.qnt`: the old-to-new switch migration (now finished).
- `run_recs.py`: the sweep. It writes one model per design (proposed plus each ablation) and scenario into `gen/`,
  runs `quint run`/`verify` on each and writes `results.json` and `results.md`. Pass = the proposed design is ok in
  every scenario and every ablation is caught. `sweep_baseline.md` is the accepted baseline.
- `topic_open.qnt`: `pjcode`/`polianka topic open` against a topic in every state (node down, starting, loading,
  closing, stopping; manager paused, ended; hub-homed, hub down; renamed, several per folder, concurrent opens).
  Sweep: `python3 run_topic_open.py` (about a minute) writes `topic_open_results.md`; notes in `topic_open.md`.
- `coverage.md`: every property mapped to its Elixir test and live monitor (file:line).
- The replay tests use smaller models under `test/records/fixtures/*.qnt` and `test/watches/fixtures/`.

Run: `cd quint && python3 run_recs.py` (needs `quint` on PATH, about 8 minutes).
