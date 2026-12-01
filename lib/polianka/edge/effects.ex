defmodule Polianka.Edge.Effects do
  @moduledoc """
  The effect port of the edge command families (step 10).

  A family (`Polianka.Edge.Commands.*`) decides: it reads rows, computes the reply and the next state, and names
  every effect on the outside world through this module (a published event, a message to a session, an rpc, a
  grant on the broker, a file write, a job started off the topic edge). It never calls a session, the broker, the
  harness, a task or the disk itself. `impl(st)` is `Polianka.Edge.Effects.Live` unless the runtime options carry
  `:effects` (a module with these callbacks): a family runs with no process behind it under a recording
  implementation (`test/edge/commands_effects_test.exs`).

  An effect is a call here rather than an item in a returned list because a reply or the next state often depends on
  its result (a grant id, a failed undo, a release answer). Slow work crosses as data: `defer/5` takes a job
  (`{:busy_in, sid}`, `{:write_files, root, files}`, `{:close_now, groups, ids}`) and a continuation `{module, fun, args}`, and the Live
  implementation turns the job into the function `Defer` runs off the edge.

  The state-transforming helper modules a family also uses (`Sessions`, `Answers`, `Roots`, `Stale`, `Notes`,
  `Launch`, `Restarts`, `Models`) stay impure and are reached only from the families that own those transitions.
  """

  @type st :: map
  @type row :: map

  @callback publish(st, row, String.t(), map) :: term
  @callback send_message(st, String.t(), String.t()) :: term
  @callback deliver_message(st, String.t(), String.t()) :: :ok
  @callback history(st, String.t()) :: term
  @callback rpc_async(st, row, map) :: :ok
  @callback deliver_rpc(st, row, map, term, String.t()) :: :ok
  @callback finalize_when_idle(st, String.t()) :: :ok
  @callback send_when_up(st, String.t(), String.t()) :: :ok
  @callback defer(map, st, tuple, {module, atom, list}, pos_integer) :: {term, st}
  @callback broker_answer(st, String.t(), String.t(), term) :: term
  @callback create_grant(st, map, String.t()) :: term
  @callback revoke_grant(st, String.t(), String.t() | nil, String.t() | nil, String.t()) :: term
  @callback put_view(st, pid, map) :: :ok
  @callback studio_undo(st, String.t(), String.t(), boolean) :: {:ok, map} | {:error, String.t(), String.t()}
  @callback release(st, String.t(), String.t()) :: term
  @callback procs(st, String.t()) :: [term]

  @doc "The implementation for this runtime: `st.o[:effects]` or `Live`."
  @spec impl(st) :: module
  def impl(st), do: st.o[:effects] || Polianka.Edge.Effects.Live

  @doc "Publish `type` for session or topic row `s`."
  def publish(st, s, type, payload), do: impl(st).publish(st, s, type, payload)
  @doc "Send `text` to session `sid` now."
  def send_message(st, sid, text), do: impl(st).send_message(st, sid, text)
  @doc "Send `text` to `sid` ordered with its other deliveries."
  def deliver_message(st, sid, text), do: impl(st).deliver_message(st, sid, text)
  @doc "The history reply of session `sid`, or `{:error, :unsupported}`."
  def history(st, sid), do: impl(st).history(st, sid)
  @doc "Run the rpc `req` for session row `s` off the edge."
  def rpc_async(st, s, req), do: impl(st).rpc_async(st, s, req)
  @doc "Deliver the rpc `req` to manager row `mgr`, ordered with its other deliveries."
  def deliver_rpc(st, mgr, req, cid, actor), do: impl(st).deliver_rpc(st, mgr, req, cid, actor)
  @doc "Once `sid` is idle, send `{:finalize_complete, sid}` to the edge."
  def finalize_when_idle(st, sid), do: impl(st).finalize_when_idle(st, sid)
  @doc "Send `text` to `sid` as soon as its server is up."
  def send_when_up(st, sid, text), do: impl(st).send_when_up(st, sid, text)
  @doc "Start `job` off the edge; `cont` answers (see `Defer`)."
  def defer(c, st, job, cont, ms), do: impl(st).defer(c, st, job, cont, ms)
  @doc "Approve or deny a broker card."
  def broker_answer(st, ask, approver, option), do: impl(st).broker_answer(st, ask, approver, option)
  @doc "Create a standing grant."
  def create_grant(st, attrs, path), do: impl(st).create_grant(st, attrs, path)
  @doc "Revoke a standing grant."
  def revoke_grant(st, gid, sid, topic, path), do: impl(st).revoke_grant(st, gid, sid, topic, path)
  @doc "Merge `view` into the prompt view of topic root `root`."
  def put_view(st, root, view), do: impl(st).put_view(st, root, view)
  @doc "Undo the last studio turn of `sid` in `cwd`."
  def studio_undo(st, cwd, sid, force?), do: impl(st).studio_undo(st, cwd, sid, force?)
  @doc "Release the run of session `sid`."
  def release(st, sid, run), do: impl(st).release(st, sid, run)
  @doc "Processes still running in `run`."
  def procs(st, run), do: impl(st).procs(st, run)
end
