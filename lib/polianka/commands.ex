defmodule Polianka.Commands do
  @moduledoc """
  Caller side of the command log. `await/3` waits for the result of one command: it subscribes to
  `"cmd:<id>"` first and then reads the command, so a result that lands in between is not lost.
  """

  @done ["ok", "failed", "error", "expired"]

  @doc "Wait for the result of command `id` on `topic`. Returns `{:ok, command}` or `{:error, :timeout}`."
  def await(topic, id, timeout \\ 30_000) when is_binary(id) do
    Phoenix.PubSub.subscribe(Polianka.PubSub, "cmd:" <> id)

    try do
      case safe_get(topic, id) do
        {:ok, %{"status" => s} = c} when s in @done -> {:ok, c}
        _ -> receive_result(id, timeout)
      end
    after
      Phoenix.PubSub.unsubscribe(Polianka.PubSub, "cmd:" <> id)
    end
  end

  defp safe_get(topic, id) do
    Polianka.Topic.get_command(topic, id)
  catch
    _, _ -> :error
  end

  defp receive_result(id, timeout) do
    receive do
      {:command_result, ^id, c} -> {:ok, c}
    after
      timeout -> {:error, :timeout}
    end
  end
end
