defmodule Polianka.Harness.Jcode do
  @moduledoc "The jcode implementation of the `Polianka.Harness` behaviours: thin delegates (the wire bodies live in `Jcode.Requests`)."
  @behaviour Polianka.Harness
  @behaviour Polianka.Harness.Wire
  @behaviour Polianka.Harness.Session
  @behaviour Polianka.Harness.Control
  @behaviour Polianka.Harness.Models
  @behaviour Polianka.Harness.Home
  import Kernel, except: [send: 2]
  alias Polianka.Harness.Jcode.{HomeFiles, Requests}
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
  def stale_config?(run, home), do: Daemon.stale_config?(run, home)
  @impl Polianka.Harness
  def stale_sandbox(opts), do: Daemon.stale_sandbox(opts)
  @impl Polianka.Harness
  def reap(run, reason \\ :user), do: Daemon.reap(run, reason)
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
  def edge_id, do: Daemon.edge_id()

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
  @impl Polianka.Harness.Wire
  def pause(conn), do: Conn.pause(conn)
  @impl Polianka.Harness.Wire
  def resume(conn), do: Conn.resume(conn)

  @impl Polianka.Harness.Session
  defdelegate send(d, msg), to: Requests
  @impl Polianka.Harness.Session
  defdelegate steer(d, msg, extra), to: Requests
  @impl Polianka.Harness.Session
  defdelegate tool_result(d, call_id, output, error), to: Requests
  @impl Polianka.Harness.Session
  defdelegate background_tool(d), to: Requests
  @impl Polianka.Harness.Session
  defdelegate cancel_queued(d, client_ids), to: Requests
  @impl Polianka.Harness.Session
  defdelegate history(d), to: Requests
  @impl Polianka.Harness.Session
  defdelegate peek(d, limit), to: Requests
  @impl Polianka.Harness.Session
  defdelegate mark_saved(d, label), to: Requests
  @impl Polianka.Harness.Session
  defdelegate configure_tools(d, tools), to: Requests
  @impl Polianka.Harness.Session
  defdelegate control(d, body), to: Requests
  @impl Polianka.Harness.Session
  defdelegate ask(d, body), to: Requests
  @impl Polianka.Harness.Session
  defdelegate epoch(d), to: Requests
  @impl Polianka.Harness.Session
  defdelegate steer_urgent?(msg), to: Requests

  @impl Polianka.Harness.Control
  defdelegate abort(by), to: Requests
  @impl Polianka.Harness.Control
  defdelegate steer_text(text, urgent), to: Requests
  @impl Polianka.Harness.Control
  defdelegate clear(), to: Requests
  @impl Polianka.Harness.Control
  defdelegate cancel_all_queued(), to: Requests
  @impl Polianka.Harness.Control
  defdelegate set_model(spec), to: Requests
  @impl Polianka.Harness.Control
  defdelegate set_effort(level), to: Requests
  @impl Polianka.Harness.Control
  defdelegate pop_stopped_by(body), to: Requests
  @impl Polianka.Harness.Control
  defdelegate kind(body), to: Requests
  @impl Polianka.Harness.Control
  defdelegate compact(), to: Requests
  @impl Polianka.Harness.Control
  defdelegate history(), to: Requests
  @impl Polianka.Harness.Control
  defdelegate send_quiet(text), to: Requests
  @impl Polianka.Harness.Control
  defdelegate setting(body), to: Requests

  @impl Polianka.Harness.Models
  def provider_key(name), do: Catalog.provider_key(name)
  @impl Polianka.Harness.Models
  def provider_of_model(id), do: Catalog.provider_of_model(id)
  @impl Polianka.Harness.Models
  def model_spec(provider, id), do: Catalog.model_spec(provider, id)
  @impl Polianka.Harness.Models
  def split_model(model), do: Catalog.split_model(model)
  @impl Polianka.Harness.Models
  def effort(level), do: Catalog.effort(level)
  @impl Polianka.Harness.Models
  def apply_thinking(req, level), do: Catalog.apply_thinking(req, level)
  @impl Polianka.Harness.Models
  def refusal(error), do: Catalog.refusal(error)
  @impl Polianka.Harness.Models
  def live(req, opts), do: Catalog.live(req, opts)
  @impl Polianka.Harness.Models
  def unavailable_after_auth_refresh(req, provider, id, opts),
    do: Catalog.unavailable_after_auth_refresh(req, provider, id, opts)

  @impl Polianka.Harness.Home
  def api_socket(run), do: Daemon.paths(run).api
  @impl Polianka.Harness.Home
  defdelegate home_layout(home), to: HomeFiles
  @impl Polianka.Harness.Home
  defdelegate seed_home(from, to), to: HomeFiles
  @impl Polianka.Harness.Home
  defdelegate pin_effort(home, level), to: HomeFiles
  @impl Polianka.Harness.Home
  defdelegate follow_providers(home, user_home), to: HomeFiles
end
