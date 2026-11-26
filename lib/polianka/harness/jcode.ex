defmodule Polianka.Harness.Jcode do
  @moduledoc "The jcode implementation of the `Polianka.Harness` behaviours: thin delegates, timeouts and arguments untouched."
  @behaviour Polianka.Harness
  @behaviour Polianka.Harness.Wire
  @behaviour Polianka.Harness.Models
  @behaviour Polianka.Harness.Home
  alias Polianka.Jcode.{Catalog, Conn, Daemon}

  @impl Polianka.Harness
  def ensure(opts), do: Daemon.ensure(opts)
  @impl Polianka.Harness
  def binary(opt), do: Daemon.configured_bin(opt)
  @impl Polianka.Harness
  def binary_id(bin), do: Daemon.bin_id(bin)
  @impl Polianka.Harness
  def launched_binary_id(run), do: Daemon.launched_bin_id(run)
  @impl Polianka.Harness
  def stale_binary?(run, bin), do: Daemon.stale_bin?(run, bin)
  @impl Polianka.Harness
  def stale_sandbox(opts), do: Daemon.stale_sandbox(opts)
  @impl Polianka.Harness
  def reap(run), do: Daemon.reap(run)
  @impl Polianka.Harness
  def sweep(root, keep, opts), do: Daemon.sweep(root, keep, opts)
  @impl Polianka.Harness
  def note_lost(run, why), do: Daemon.note_lost(run, why)
  @impl Polianka.Harness
  def take_lost_note(run), do: Daemon.take_lost_note(run)
  @impl Polianka.Harness
  def lost_text(note), do: Daemon.lost_text(note)
  @impl Polianka.Harness
  def ghosts?(run), do: Daemon.ghost?(run)
  @impl Polianka.Harness
  def kill_ghosts(run), do: Daemon.kill_ghosts(run)
  @impl Polianka.Harness
  def child_procs(run), do: Daemon.child_procs(run)
  @impl Polianka.Harness
  def procs(run), do: Daemon.procs(run)
  @impl Polianka.Harness
  def epoch(run), do: Daemon.epoch(run)

  @impl Polianka.Harness.Wire
  def handshake(opts), do: Conn.handshake(opts)
  @impl Polianka.Harness.Wire
  def adopt(conn, sock, info, owner), do: Conn.adopt(conn, sock, info, owner)
  @impl Polianka.Harness.Wire
  def request(conn, body, timeout), do: Conn.request(conn, body, timeout)
  @impl Polianka.Harness.Wire
  def cast(conn, body), do: Conn.cast(conn, body)
  @impl Polianka.Harness.Wire
  def detach(conn), do: Conn.detach(conn)

  @impl Polianka.Harness.Models
  def provider_key(name), do: Catalog.provider_key(name)
  @impl Polianka.Harness.Models
  def provider_of_model(id), do: Catalog.provider_of_model(id)
  @impl Polianka.Harness.Models
  def model_spec(provider, id), do: Catalog.model_spec(provider, id)
  @impl Polianka.Harness.Models
  def effort(level), do: Catalog.effort(level)
  @impl Polianka.Harness.Models
  def apply_thinking(req, level), do: Catalog.apply_thinking(req, level)
  @impl Polianka.Harness.Models
  def refusal(error), do: Catalog.refusal(error)
  @impl Polianka.Harness.Models
  def live(req, opts), do: Catalog.live(req, opts)
  @impl Polianka.Harness.Models
  def unavailable_after_auth_refresh(req, provider, id, opts), do: Catalog.unavailable_after_auth_refresh(req, provider, id, opts)

  @impl Polianka.Harness.Home
  def api_socket(run), do: Daemon.paths(run).api
end
