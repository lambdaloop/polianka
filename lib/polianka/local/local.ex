defmodule Polianka.Local do
  @moduledoc """
  Edge-local Unix socket speaking `local.json` (spec §5.2, §10): the pi adapter
  (host + extension) is its only peer. One `Polianka.Local.Conn` process per
  connection; auth is the socket file mode (0600, under a 0700 runtime dir).

  Child spec: `{Polianka.Local, path: "/run/.../edge.sock", router: {Polianka.Pi, :route_hello, []}}`.
  `router` is called as `apply(m, f, [hello_frame, conn_pid | args])` from the
  connection process and returns `{:ok, target_pid, welcome_frame | nil}` or
  `{:error, reason}`; frames after the hello go to `target_pid` as
  `{:local_frame, conn_pid, frame}`, and the target writes back with
  `Polianka.Local.Conn.send_frame/2`.
  """
  use Supervisor

  @frames %{
    "hello_child" => "HelloChildFrame",
    "host_event" => "HostEventFrame",
    "host_res" => "HostResFrame",
    "tool_req" => "ToolReqFrame",
    "decide" => "DecideFrame",
    "pi_event" => "PiEventFrame",
    "ping" => "LocalPingFrame"
  }

  @doc "Bundle definition for an inbound frame type (nil: accepted unvalidated, additionalProperties everywhere)."
  def definition_for(t) do
    name = @frames[t]
    if name && Map.has_key?(Polianka.Protocol.definitions(), name), do: name
  end

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    conns = Module.concat(Keyword.get(opts, :name, __MODULE__), Conns)
    children = [
      {DynamicSupervisor, name: conns, strategy: :one_for_one, max_children: Keyword.get(opts, :max_conns, 256)},
      {Polianka.Local.Listener, Keyword.put(opts, :conns, conns)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc "Default socket path: `<runtime_dir>/edge.sock` (`config :polianka, :runtime_dir`, else $XDG_RUNTIME_DIR/polianka)."
  def default_path do
    dir =
      Application.get_env(:polianka, :runtime_dir) ||
        Path.join(System.get_env("XDG_RUNTIME_DIR") || System.tmp_dir!(), "polianka")

    Path.join(dir, "edge.sock")
  end
end
