defmodule Polianka.Commands.Tick do
  @moduledoc """
  The command log's periodic tick for one topic server. It records stuck counts (`Stuck.note/2`), samples the
  tables replay check (`TablesParity.sample/1`), and re-arms while commands are still open. The topic server
  also resumes open commands on each tick (`CommandLog.resume_open/1`), so a command that could not be sent is retried.
  """
  alias Polianka.Commands.Stuck

  @final ["ok", "error", "failed", "dead", "expired"]

  @doc "Arm one `:command_tick` for the calling topic server (once until it fires)."
  def arm do
    unless Process.get(:command_tick_armed) do
      Process.put(:command_tick_armed, true)
      Process.send_after(self(), :command_tick, Polianka.Config.get(:command_tick_ms))
    end

    :ok
  end

  @doc "The tick: record stuck counts, sample the tables check, re-arm while commands are open."
  def tick(st) do
    Process.delete(:command_tick_armed)
    do_tick(st)
  rescue
    e -> tick_failed(st, Exception.format(:error, e, __STACKTRACE__))
  catch
    kind, reason -> tick_failed(st, Exception.format(kind, reason, __STACKTRACE__))
  end

  # the tick is a diagnostic: whatever it hits (a missing module, a bad path) is logged and dropped,
  # never allowed to take the topic server down with it
  defp tick_failed(st, text) do
    require Logger
    Logger.error("command tick failed for #{inspect(st.topic)}: #{text}")
    Polianka.Counters.crash("command_tick", String.slice(text, 0, 200))
    :ok
  end

  defp do_tick(st) do
    Stuck.note(st.topic, Stuck.summarize(st.proj))
    Polianka.Topic.TablesParity.sample(st.topic)
    if Enum.any?(st.commands, fn {_, c} -> c["status"] not in @final end), do: arm()
    :ok
  end
end
