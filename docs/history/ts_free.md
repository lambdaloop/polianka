# No dependence on the TS repo (../polianka)

The Elixir node, its build and its tests do not read `../polianka`. The TS stack is retired: there is no
`/ws/ext` socket, no adopt or rollback path, no `ext` HTTP forward and no per-topic runtime flag.
Vendored at TS commit f5b4fe0 and owned here from now on (edit in place):

- `priv/prompts/`: role prompts and modes. Default `:prompts_dir` is
  `Application.app_dir(:polianka, "priv/prompts")` (release-safe); `POLIANKA_PROMPTS_DIR` overrides.
- `priv/protocol/schemas/`: protocol schemas. `mix polianka.gen` reads them (`POLIANKA_SCHEMAS` overrides).
- `lib/polianka/tools/defs.json`: tool defs, the source of truth. `gen_defs.mjs` is only an optional
  importer from a TS tool table checkout.
- Browser check scripts use this repo's pixi `web` env (`pixi install -e web`,
  `pixi run -e web playwright-install`) and `scripts/shots.py` (`chromium_path`).

## Import only: what remains and why

- `mix polianka.import_pi --folder DIR --topic NAME [--home DIR]`: seeds a jcode home from a pi session topic
  (`Polianka.Pi.Switch.prepare_jcode_root/3`) and imports later pi deltas. Pi is read, never written.
- `/api/pair/start`, `/api/pair/poll`, `/api/blob/:sha`, `/api/evals/:run_id`: native host API routes
  (`PoliankaWeb.HostApiController`) that replaced the old `/ext` forward. Pairing and bearer auth use `HostStore`.
- Edge.Runtime boot clears the old kv keys `runtimes` and `locks` (logging any topic that was not Elixir-run).
  Sessions written by the old hand-over keep their own home and run dir (`legacy_home_layout`).
- Still reading the TS repo, on purpose: `scripts/parity_shots.{sh,py}` (TS hub vs Elixir comparison),
  `test/root/fixtures/gen.ts` and `test/projection/rebuild_ref.py` (regenerate golden fixtures; not part of `mix test`),
  `e2e/one_topic`.
- `docs/*`: historical references (`plan.md`, `hosts-plan.md`).
