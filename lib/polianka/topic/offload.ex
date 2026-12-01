defmodule Polianka.Topic.Offload do
  @moduledoc """
  Runs work that waits on the store or reads a lot of rows away from `Topic.Server`, so the server keeps taking calls.
  A task under `Polianka.Tasks` (run inline where that supervisor is not running, e.g. a bare topic node).
  The caller decides how the answer comes back (`GenServer.reply/2` from the task, or a message to the server).
  """

  @spec start((-> any())) :: {:ok, pid()} | {:error, term()}
  def start(fun) do
    if Process.whereis(Polianka.Tasks) do
      case Task.Supervisor.start_child(Polianka.Tasks, fun) do
        {:ok, pid} -> {:ok, pid}
        {:ok, pid, _info} -> {:ok, pid}
        other -> {:error, other}
      end
    else
      fun.()
      {:ok, self()}
    end
  end
end
