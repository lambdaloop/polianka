defmodule Polianka.Session.Submit do
  @moduledoc """
  `Polianka.Session.Server.submit/2` (step 06 leftover, built in step 21): one entry for a command that
  becomes a message for a session. `class` picks the call: `:follow_up` (default) is `send_message`,
  `:steer` is `steer`. Options carried on the command (`cmd_id`, `actor`, `via`, `images`, `reminder`,
  `after_turn`) are those the two calls take. Returns what the call returns (`:ok`, `{:ok, _}`, `{:error, _}`)
  or `{:error, :noproc}` when the session server is gone, so `Polianka.Edge.Delivery` can retry it.
  """
  alias Polianka.Session.Server

  @keys [:cmd_id, :actor, :via, :images, :reminder, :after_turn]

  @spec submit(String.t(), map) :: term
  def submit(id, %{text: text} = cmd) when is_binary(text) do
    opts = cmd |> Map.take(@keys) |> Enum.reject(fn {_, v} -> is_nil(v) end)

    case Map.get(cmd, :class, :follow_up) do
      :steer -> Server.steer(id, text, Keyword.delete(opts, :after_turn))
      _ -> Server.send_message(id, text, opts)
    end
  catch
    :exit, {r, _} when r in [:noproc, :normal, :shutdown] -> {:error, :noproc}
  end
end
