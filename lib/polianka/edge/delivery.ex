defmodule Polianka.Edge.Delivery do
  @moduledoc """
  A message for one session goes through the command queue like every other command (step 06):
  `Polianka.Commands.Queue` keeps the messages of one session in order, retries a transient error
  (session server briefly gone, slow or errored) with backoff until the deadline, and answers by
  calling `on_fail` when it gave up. Sends carrying a hub command id are deduplicated by Session.Server
  (seen_cmds), so a retry after a timeout that did land is not sent twice.
  """
  alias Polianka.Commands.Queue

  @doc """
  Queue `fun` (returns `:ok | {:ok, _} | {:error, reason}` or exits) for `sid`. Options: `:on_fail`
  (called with the reason when the delivery is dead or expired), `:deadline_ms`.
  Returns `:ok`, or `:no_supervisor` when the queue is not running (the caller then runs `fun` itself).
  """
  def deliver(sid, fun, opts \\ []) when is_function(fun, 0) do
    on_fail = opts[:on_fail]

    item = %{
      id: "d-" <> Integer.to_string(System.unique_integer([:positive, :monotonic])),
      cmd: %{"op" => "deliver", "node" => sid, "created_at" => DateTime.to_iso8601(DateTime.utc_now())},
      frame: %{"op" => "deliver"},
      send: fn -> attempt(fun) end,
      reply_to: nil,
      patient: true,
      deadline_ms: opts[:deadline_ms] || Polianka.Config.get(:outbox_deadline_ms),
      on_done: fn
        %{"ok" => false, "error" => e} -> if on_fail, do: on_fail.(e)
        _ -> :ok
      end
    }

    case Queue.submit("session:" <> sid, item) do
      :no_supervisor -> :no_supervisor
      _ -> :ok
    end
  end

  @doc "Queue a message command (`Polianka.Session.Server.submit/2`: `%{text:, class:, cmd_id:, ...}`) for `sid`."
  def submit(sid, %{text: _} = cmd, opts \\ []),
    do: deliver(sid, fn -> Polianka.Session.Server.submit(sid, cmd) end, opts)

  defp attempt(fun) do
    case fun.() do
      {:error, r} -> {:error, r}
      {:ok, r} -> {:ok, r}
      _ -> {:ok, %{}}
    end
  catch
    :exit, {r, _} -> {:error, exit_reason(r)}
    :exit, r -> {:error, exit_reason(r)}
    k, e -> {:error, "crash: " <> inspect({k, e}, limit: 10)}
  end

  defp exit_reason(r) when r in [:normal, :shutdown, :killed], do: :noproc
  defp exit_reason({:shutdown, _}), do: :noproc
  defp exit_reason(r), do: r
end
