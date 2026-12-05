defmodule Polianka.Tools.Hub.DeliverRetry do
  @moduledoc """
  Retries a session message that found no host connected (stage 1 wake reliability).

  `EdgeIo.deliver` answers `{:ok, :queued_no_host}` when no host is connected, which is not a delivery.
  The caller starts this task: it tries again after 30 s, 60 s and 120 s and logs a warning when every
  try fails. Delivery is keyed by the cmd id ("msg:" <> key), so a retry cannot deliver the message twice.
  The waits run in that supervised Bg task, so a blocked wait holds only this task.
  """

  require Logger
  alias Polianka.Tools.Hub.EdgeIo

  @backoff_s [30, 60, 120]

  @doc "Starts the retry task for one message."
  def start(ctx, sid, as, msg) do
    Polianka.Bg.start("deliver retry #{ctx.key}", {__MODULE__, :run, [ctx, sid, as, msg]})
  end

  @doc """
  Runs the retries. Returns `{:delivered, how}`, `{:error, reason}`, or `:gave_up` after the last retry.
  `opts` injects `:deliver` (a zero-arity fun) and `:sleep` (a fun taking milliseconds) for tests.
  """
  def run(ctx, sid, as, msg, opts \\ []) do
    deliver = opts[:deliver] || fn -> EdgeIo.deliver(ctx, sid, as, msg) end
    sleep = opts[:sleep] || (&Process.sleep/1)
    loop(ctx, deliver, sleep, @backoff_s)
  end

  defp loop(ctx, deliver, sleep, [wait | rest]) do
    sleep.(wait * 1000)

    case deliver.() do
      {:ok, :queued_no_host} when rest != [] ->
        loop(ctx, deliver, sleep, rest)

      {:ok, :queued_no_host} ->
        Logger.warning("message msg:#{ctx.key} not delivered: no host connected after the retries")
        :gave_up

      {:ok, how} ->
        {:delivered, how}

      {:error, e} ->
        Logger.warning("message msg:#{ctx.key} retry failed: #{inspect(e)}")
        {:error, e}
    end
  end
end
