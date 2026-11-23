# No dependence on the TS repo (../polianka)

The Elixir node, its build and its tests do not read `../polianka`. Vendored at TS commit f5b4fe0
and owned here from now on (edit in place):

- `priv/prompts/`: role prompts and modes (ext/prompts layout). Default `:prompts_dir` is
  `Application.app_dir(:polianka, "priv/prompts")` (release-safe); `POLIANKA_PROMPTS_DIR` overrides.
- `priv/protocol/schemas/`: protocol schemas. `mix polianka.gen` reads them (`POLIANKA_SCHEMAS` overrides).
- `lib/polianka/tools/defs.json`: tool defs, the source of truth. `gen_defs.mjs` is only an optional
  importer from a TS tool table checkout.
- Browser check scripts use this repo's pixi `web` env (`pixi install -e web`,
  `pixi run -e web playwright-install`) and `scripts/shots.py` (`chromium_path`).

Still tied to the TS repo, on purpose:

- `scripts/rollback_to_ts.py`: rolling back to the TS stack inherently needs it.
- `scripts/parity_shots.{sh,py}`: TS hub vs Elixir comparison, uses the TS repo's shots tool.
- `test/root/fixtures/gen.ts`, `test/projection/rebuild_ref.py`, `e2e/adopt`, `e2e/one_topic`:
  regenerate golden fixtures from / run against the TS reference; not part of `mix test`.
- `docs/*`: historical references.
