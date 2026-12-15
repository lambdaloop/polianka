defmodule Polianka.Tools.Files do
  @moduledoc """
  Edge-side file tools: `hub_spec`, `hub_fix`, `hub_studio`, ported from the TS runtime
  (`ext/src/runtime/root.ts:4907-4994`, `build/spec.ts`, `build/fix.ts`, `build/studio.ts`).

      Polianka.Tools.Files.call(ctx, "hub_spec", %{"op" => "draft", "title" => "x"})
      #=> {:ok, %{"text" => ..., "details" => ...}} | {:error, "refused: code: msg"}

  State lives in the topic folder (`ctx[:repo] || ctx.cwd`):
  `dev/specs/<task>.md`, `dev/topics/<topic>/build/{build,tasks}.json`, `build/snapshots/`,
  `dev/topics/<topic>/fix/F<n>.json`, `dev/topics/<topic>/studio/<set>.json`,
  `dev/sessions/<name>/studio/<set>/v<n>.<ext>`.

  Events (`build.gate`, `build.task`, `studio.version`, `post.created`, `ask.created`,
  `ask.cancelled`) go through `ctx[:emit]` (`fn type, node, payload, takeaway`), default
  `Polianka.Edge.Runtime.HostDeps.emit/4`, so the cards appear like the broker's.
  Ask ids are minted here (`a` <> ULID). Optional ctx: `:present` (`() -> bool`, Lili present;
  default true), `:now` (`() -> iso string`), `:session_name` (`sid -> name`),
  `:auto_add` (`sid, rel, note -> text | nil`, D56 access writes), `:fix_max`.

  Ask answers: `on_spec_answered/3` and `on_fix_answered/3` (TS `onAskAnswered`).
  """

  alias Polianka.Tools.Files.Fix
  alias Polianka.Tools.Files.SpecOps
  alias Polianka.Tools.Files.Studio

  defmodule BuildError do
    defexception [:code, :message]
  end

  # ============================================================== entry
  def call(ctx, tool, args) when tool in ["hub_spec", "hub_fix"] do
    if Polianka.Tools.Worktree.manager?(ctx),
      do:
        {:error,
         "refused: manager: #{tool} is how a session builds; the manager reviews specs and fixes, it does not write them"},
      else: run(ctx, tool, args)
  end

  def call(ctx, tool, args), do: run(ctx, tool, args)

  defp run(ctx, tool, args) do
    case tool do
      "hub_spec" -> SpecOps.spec(ctx, args)
      "hub_fix" -> Fix.fix(ctx, args)
      "hub_studio" -> Studio.studio(ctx, args)
    end
  rescue
    e in BuildError -> {:error, "refused: #{e.code}: #{e.message}"}
  end

  # ---------------------------------------------------------- public API (delegated)

  defdelegate normalize_spec(text), to: Polianka.Tools.Files.SpecText
  defdelegate spec_sha(text), to: Polianka.Tools.Files.SpecText
  defdelegate parse_spec(text), to: Polianka.Tools.Files.SpecText
  defdelegate spec_skeleton(title, suggestion \\ nil), to: Polianka.Tools.Files.SpecText
  defdelegate glob_match(p, g), to: Polianka.Tools.Files.SpecText
  defdelegate glob_covers(g, o), to: Polianka.Tools.Files.SpecText
  defdelegate globs_overlap(a, b), to: Polianka.Tools.Files.SpecText
  defdelegate line_delta(a, b), to: Polianka.Tools.Files.SpecText
  defdelegate widened_files(prev, next), to: Polianka.Tools.Files.SpecText
  defdelegate load(ctx), to: Polianka.Tools.Files.Store
  defdelegate get(ctx, p), to: Polianka.Tools.Files.Store
  defdelegate contained!(ctx, p, what), to: Polianka.Tools.Files.Store
  defdelegate create_ask(ctx, draft), to: Polianka.Tools.Files.Store
  defdelegate draft(ctx, a), to: Polianka.Tools.Files.SpecOps
  defdelegate submit(ctx, a), to: Polianka.Tools.Files.SpecOps
  defdelegate ask_body(a), to: Polianka.Tools.Files.SpecOps
  defdelegate set_ask(ctx, p, ask_id), to: Polianka.Tools.Files.SpecOps
  defdelegate on_spec_answered(ctx, ask, ans), to: Polianka.Tools.Files.SpecAnswer
  defdelegate tasks_of(ctx, p), to: Polianka.Tools.Files.Tasks
  defdelegate validate_tasks(g, tasks), to: Polianka.Tools.Files.Tasks
  defdelegate register_tasks(ctx, a), to: Polianka.Tools.Files.Tasks
  defdelegate on_spec_edited(ctx, spec_path, by, node \\ nil), to: Polianka.Tools.Files.Tasks
  defdelegate on_agent_file_write(ctx, path, cwd \\ nil), to: Polianka.Tools.Files.Tasks
  defdelegate summary(ctx, a), to: Polianka.Tools.Files.Tasks
  defdelegate fixes(ctx), to: Polianka.Tools.Files.Fix
  defdelegate patch_stats(patch), to: Polianka.Tools.Files.Fix
  defdelegate bad_paths(files), to: Polianka.Tools.Files.Fix
  defdelegate patch_paths(patch), to: Polianka.Tools.Files.Fix
  defdelegate on_fix_answered(ctx, ask, ans), to: Polianka.Tools.Files.Fix
  defdelegate apply_approved(ctx, id), to: Polianka.Tools.Files.Fix
end
