defmodule Polianka.Commands do
  @moduledoc """
  Caller side of the command log. `await/4` waits for the result of one command: it subscribes to
  `"cmd:<id>"` first and then reads the command, so a result that lands in between is not lost.

  A command is read from where it is acked: the topic's command log (default) or, with `status: fun`, the
  `EdgeLink.Core` that queued it for an edge (`id` is then the core's idem key, `fun.(id)` its `command_status`). Both broadcast the same
  `{:command_result, id, command}` on `"cmd:<id>"`.
  """

  @done ["ok", "failed", "error", "dead", "expired"]
  @core_done ["applied", "failed", "expired", "unknown"]
  @reread_ms 200

  @doc """
  Wait for the result of command `id` (on `topic`, or on the core read by `opts[:status]`). Returns `{:ok, command}` or
  `{:error, :timeout}`.
  """
  def await(topic, id, timeout \\ 30_000, opts \\ []) when is_binary(id) do
    pubsub? = Process.whereis(Polianka.PubSub) != nil
    if pubsub?, do: Phoenix.PubSub.subscribe(Polianka.PubSub, "cmd:" <> id)

    try do
      loop(reader(topic, id, opts[:status]), id, System.monotonic_time(:millisecond) + timeout, opts[:status] != nil)
    after
      if pubsub?, do: Phoenix.PubSub.unsubscribe(Polianka.PubSub, "cmd:" <> id)
      flush(id)
    end
  end

  # a result that landed after the read but before the unsubscribe is still in the mailbox: the caller never asked
  # for it (it is not a message of the caller's own), so it must not leak into whatever the caller receives next
  defp flush(id) do
    receive do
      {:command_result, ^id, _} -> flush(id)
    after
      0 -> :ok
    end
  end

  defp loop(read, id, deadline, reread?) do
    case read.() do
      {:ok, c} ->
        {:ok, c}

      _ ->
        left = deadline - System.monotonic_time(:millisecond)
        wait = if reread?, do: min(max(left, 0), @reread_ms), else: max(left, 0)

        receive do
          {:command_result, ^id, c} -> {:ok, c}
        after
          wait -> if left > wait, do: loop(read, id, deadline, reread?), else: finish(read)
        end
    end
  end

  # one last read at the deadline: a core that does not broadcast still has its answer
  defp finish(read) do
    case read.() do
      {:ok, c} -> {:ok, c}
      _ -> {:error, :timeout}
    end
  end

  defp reader(topic, id, nil) do
    fn ->
      case safe(fn -> Polianka.Topic.get_command(topic, id) end) do
        {:ok, %{"status" => s} = c} when s in @done -> {:ok, c}
        _ -> :pending
      end
    end
  end

  defp reader(_topic, id, status) do
    fn ->
      case safe(fn -> status.(id) end) do
        %{"status" => s} = c when s in @core_done -> {:ok, c}
        _ -> :pending
      end
    end
  end

  defp safe(f) do
    f.()
  catch
    _, _ -> :error
  end
end
