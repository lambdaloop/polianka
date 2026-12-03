defmodule Polianka.Migrate do
  @moduledoc """
  The migration window (architecture plan §13): moving every topic from the live node to its own topic node in
  one frozen window, with a rollback. This is the facade; the pieces are `Migrate.Window` (the phases),
  `Migrate.Preflight`, `Migrate.Freeze`, `Migrate.Journal`, `Migrate.Fault` and `Migrate.CLI`
  (`bin/polianka-migrate`). Nothing here runs unless config `migration_window_enabled` is on, and nothing runs
  at boot except `Migrate.Freeze.restore/1`, which only rebuilds what the catalog already says.
  """
  alias Polianka.Migrate.Window

  defdelegate status(opts \\ []), to: Window
  defdelegate window(opts), to: Window, as: :run
  defdelegate resume(opts), to: Window
  defdelegate rollback(opts), to: Window
  defdelegate dry_run(opts), to: Window
end
