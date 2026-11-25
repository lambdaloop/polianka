defmodule Polianka.Harness.Jcode do
  @moduledoc "The jcode implementation of `Polianka.Harness`: thin delegates to `Polianka.Jcode.Daemon`, timeouts untouched."
  @behaviour Polianka.Harness
  alias Polianka.Jcode.Daemon

  @impl true
  def binary(opt), do: Daemon.configured_bin(opt)
  @impl true
  def stale_binary?(run, bin), do: Daemon.stale_bin?(run, bin)
  @impl true
  def stale_sandbox(opts), do: Daemon.stale_sandbox(opts)
  @impl true
  def reap(run), do: Daemon.reap(run)
  @impl true
  def note_lost(run, why), do: Daemon.note_lost(run, why)
  @impl true
  def take_lost_note(run), do: Daemon.take_lost_note(run)
  @impl true
  def lost_text(note), do: Daemon.lost_text(note)
  @impl true
  def ghosts?(run), do: Daemon.ghost?(run)
  @impl true
  def kill_ghosts(run), do: Daemon.kill_ghosts(run)
  @impl true
  def child_procs(run), do: Daemon.child_procs(run)
end
