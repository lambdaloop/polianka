defmodule Polianka.Egress do
  @moduledoc """
  Per-session network egress for sandboxed jcode sessions (see docs/egress.md).

  A session without network access runs inside `bwrap --unshare-net` (loopback
  only). Its only way out is an HTTP proxy listening on a Unix socket under the
  session run dir, bind-mounted into the sandbox at the same path (bwrap cannot
  create a new mount point such as `/run/polianka-egress.sock` under the
  read-only `--ro-bind / /` root, the host path already exists).
  Inside, a socat forwarder on `127.0.0.1:<port>` relays to that socket and the
  daemon gets `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY` pointing at it.

  Policy (map):

    * `:mode` - `:allowlist` (default; only `:allow` hosts plus provider
      defaults), `:allow_all` (any public host, every connection logged,
      loopback/private targets denied unless listed), or `:host_net`
      (no proxy, `--share-net` as before).
    * `:allow` - extra host entries: `"host"`, `"*.suffix"`, `"host:port"`.
      Bare entries allow ports 443 and 80 only.
    * `:defaults` - include `default_hosts/0` (default true).
    * `:port` - in-sandbox forwarder port (default #{18_080}).
    * `:allow_private` - in `:allowlist` mode, allow listed names that resolve
      to loopback/private addresses (default false; IP-literal entries always allowed).
    * `:grants` - standing grants (`:topic` scope), see `grant/2`.
  """

  alias Polianka.Egress.{Listener, Policy}

  @sandbox_sock "/run/polianka-egress.sock"
  @default_port 18_080

  @doc "Model provider and auth hosts jcode talks to (from jcode crates)."
  defdelegate default_hosts, to: Policy

  @doc "Path of the proxy socket inside the sandbox."
  def sandbox_sock, do: @sandbox_sock

  @doc "Socket path under a session run dir."
  def sock_path(run_dir), do: Path.join(run_dir, "egress.sock")

  @doc """
  Start the proxy for a session. Opts: `:session`, `:sock` (or `:run_dir`),
  `:policy`, `:on_event` (fun/1 receiving `%{type: :egress_denied | :egress_allowed, ...}`),
  `:max_conns` (64), `:idle_timeout` (300_000 ms), `:connect_timeout` (10_000 ms),
  `:supervisor` (default `Polianka.Egress.Supervisor`).
  Returns `{:ok, pid}`; `:host_net` policies return `:ignore`.
  """
  def start_session(opts) do
    opts = Map.new(opts)
    policy = Policy.new(Map.get(opts, :policy, %{}))

    if policy.mode == :host_net do
      :ignore
    else
      sock = Map.get_lazy(opts, :sock, fn -> sock_path(Map.fetch!(opts, :run_dir)) end)
      sup = Map.get(opts, :supervisor, Polianka.Egress.Supervisor)
      DynamicSupervisor.start_child(sup, {Listener, Map.merge(opts, %{sock: sock, policy: policy})})
    end
  end

  @doc """
  Grant a session extra egress. `session` is the session id (or listener pid).
  `g`: `:id`, `:host` (exact or `"*.suffix"`), `:port` (443), `:scope`
  (`:once` | `:topic`), `:ttl_ms` (once 10 min, topic 24 h), `:max_conns`
  (once 1, topic unlimited). Expired or used-up grants vanish.
  Standing `:topic` grants can also be given at start as `policy.grants`.

  Nothing in production calls this while `:egress` is off (the default): a session's egress
  hosts are its declared `egress` policy, passed to `start_session/1` as `policy.grants`.
  """
  def grant(session, g), do: with_listener(session, &Listener.grant(&1, g))

  @doc "Remove a grant by id."
  def revoke(session, id), do: with_listener(session, &Listener.revoke(&1, id))

  @doc "Live grants for a session."
  def grants(session), do: with_listener(session, &Listener.grants/1)

  defp with_listener(pid, f) when is_pid(pid), do: f.(pid)

  defp with_listener(session, f) do
    case Registry.lookup(Polianka.Egress.Registry, session) do
      [{pid, _} | _] -> f.(pid)
      [] -> {:error, :no_session}
    end
  end

  @doc "Stop a session proxy."
  def stop_session(pid, sup \\ Polianka.Egress.Supervisor),
    do: DynamicSupervisor.terminate_child(sup, pid)

  @doc """
  bwrap args, env and sh prelude for a session. `sock` is the host path of the
  proxy socket. Replace `--share-net` in the sandbox flags with `bwrap_args`,
  add `env` via `--setenv`, and run the command as
  `sh -c PRELUDE polianka-egress CMD ARGS...`.
  """
  def sandbox_args(policy, sock) do
    policy = Policy.new(policy)

    case policy.mode do
      :host_net ->
        {["--share-net"], [], nil}

      _ ->
        port = policy.port
        url = "http://127.0.0.1:#{port}"
        no = "localhost,127.0.0.1,::1"

        env =
          for {k, v} <- [
                {"HTTPS_PROXY", url}, {"HTTP_PROXY", url}, {"ALL_PROXY", url}, {"NO_PROXY", no}
              ],
              name <- [k, String.downcase(k)],
              do: {name, v}

        {["--unshare-net", "--bind", sock, sock], env, prelude(port, sock)}
    end
  end

  @doc "sh prelude: start socat forwarder, wait until it listens, exec the command (\"$@\")."
  def prelude(port \\ @default_port, sock \\ @sandbox_sock, socat \\ nil) do
    socat = socat || System.find_executable("socat") || "socat"
    hex = port |> Integer.to_string(16) |> String.pad_leading(4, "0")

    ~s|#{socat} TCP-LISTEN:#{port},bind=127.0.0.1,fork,reuseaddr UNIX-CONNECT:#{sock} 2>/dev/null & | <>
      ~s|i=0; while [ $i -lt 100 ] && ! grep -q ':#{hex} 00000000:0000 0A' /proc/net/tcp; do sleep 0.02; i=$((i+1)); done; | <>
      ~s|exec "$@"|
  end
end
