defmodule Polianka.Edge.Runtime.AccessWake do
  @moduledoc """
  The wake guarantee for an access answer: an answer that was recorded but whose grant never reached the session must not
  stay silent. `not_applied/4` (the host reported a failure) and `sweep/2` (an intent still waiting to be handed over after
  `access_apply_wake_s`) send one message that wakes the session and one that wakes its manager, naming what is missing and
  the remedy (`hub_access_request` with `repair: true`). `sweep/2` marks the intent (`woken_at`) so it speaks once.
  `launch_refused/3` wakes only the manager: a launch refused for a bind gap never started its session.
  """
  alias Polianka.Edge.Runtime.{AccessIntents, HostDeps}

  @remedy "Remedy: call hub_access_request with repair: true to ask for the access again (the manager decides)."

  @doc "The text for the session: what is missing and what to do."
  def session_text(ask_id, missing) do
    "[polianka] Your access answer for request #{ask_id} was recorded but the grant was not applied to your session: " <>
      "#{missing}. #{@remedy}"
  end

  @doc "The text for the manager (it carries `failed` so the manager queue wakes it)."
  def manager_text(sid, ask_id, missing) do
    "[polianka] access grant for #{sid} (request #{ask_id}) failed to apply: #{missing}. The answer is recorded but the " <>
      "session does not have the access. The session was told to use hub_access_request with repair: true; " <>
      "you decide the new request."
  end

  @doc """
  Wake the session and its manager about a grant that was not applied. `o` may carry `:note` (`fn sid, text -> :ok`) and
  `:manager` (`fn sid, text -> :ok`) for tests; they default to `HostDeps.note(sid, text, true)` and `HostDeps.manager_line/2`.
  """
  def not_applied(sid, ask_id, missing, o \\ %{}) do
    note = o[:note] || fn s, t -> HostDeps.note(s, t, true) end
    manager = o[:manager] || (&HostDeps.manager_line/2)
    note.(sid, session_text(ask_id, missing))
    manager.(sid, manager_text(sid, ask_id, missing))
    :ok
  end

  @doc "The text for the manager about a launch refused for a bind gap: the session did not start."
  def launch_text(sid, reason) do
    "[polianka] launch of #{sid} was refused, so the session did not start: #{reason}. The access record grants " <>
      "more than the sandbox binds. Fix the binds or the grant, then relaunch; you decide."
  end

  @doc """
  Wake the manager about a launch refused for a bind gap. `o` may carry `:manager` (`fn sid, text -> :ok`) for tests;
  it defaults to `HostDeps.manager_line/2`.
  """
  def launch_refused(sid, reason, o \\ %{}) do
    manager = o[:manager] || (&HostDeps.manager_line/2)
    manager.(sid, launch_text(sid, reason))
    :ok
  end

  @doc """
  Wake for every intent of `topic` that has waited longer than the bound without being handed over and has not been
  announced yet. Returns the ask ids announced. `o`: `:now` (seconds), `:bound` (seconds), `:pending` (list, for tests),
  plus the `not_applied/4` hooks.
  """
  def sweep(topic, o \\ %{}) do
    now = o[:now] || System.os_time(:second)
    bound = o[:bound] || Polianka.Config.get(:access_apply_wake_s)
    pending = o[:pending] || AccessIntents.pending(topic)

    for %{"ask" => %{"id" => id}, "session" => sid} = i <- pending,
        is_binary(sid),
        is_nil(i["woken_at"]),
        now - (i["at"] || now) >= bound do
      not_applied(sid, id, "nothing was applied within #{bound} s (the host has not taken it yet)", o)
      if is_nil(o[:pending]), do: AccessIntents.mark_woken(id, now)
      id
    end
  end
end
