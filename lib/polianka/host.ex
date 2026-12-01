defmodule Polianka.Host do
  @moduledoc """
  The hub side of the host link (step 7a): jcode Elixir supervisors the hub launched connect back
  over a local Unix socket (channel B of the jcode protocol) and say who they are with the launch
  token the hub issued them, so the hub can stop a run cleanly and ask what work it runs.

  Started under the edge supervisor only when `config :polianka, :host_link` is true (changing it
  needs an edge restart). The socket is `:host_sock` when set, else
  `$XDG_RUNTIME_DIR/polianka-host.sock`, else `/tmp/polianka-host-<uid>/host.sock`.

  Children (rest for one): `Polianka.Host.Registry` (tokens and per-run state),
  `Polianka.Host.Conns` (one `Polianka.Host.Conn` per connection) and `Polianka.Host.Listener`.
  Every function here is safe to call when the host link is off: lookups return nil or [] and
  requests `{:error, :not_connected}`.
  """
  use Supervisor
  require Logger

  alias Polianka.Host.{Conn, Listener, Registry}
  alias Polianka.Persist.Raw

  @timeout 10_000

  @doc false
  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    {path, create} =
      case Keyword.fetch(opts, :path) do
        {:ok, path} -> {path, Keyword.get(opts, :create_dir, false)}
        :error -> default_path()
      end

    children = [
      Registry,
      {DynamicSupervisor, name: Polianka.Host.Conns, strategy: :one_for_one},
      {Listener, path: path, create_dir: create}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc "Whether the host link is configured on (`config :polianka, :host_link`)."
  @spec configured?() :: boolean
  def configured?, do: Polianka.Config.get(:host_link) == true

  @doc "Whether the host link runs: configured on and its registry and listener are up."
  @spec enabled?() :: boolean
  def enabled?, do: configured?() and Registry.running?() and Listener.path() != nil

  @doc "The socket path: the live listener's, else the configured or default one."
  @spec sock_path() :: Path.t()
  def sock_path, do: Listener.path() || elem(default_path(), 0)

  # {path, create_dir?}: only the /tmp fallback directory is ours to create
  defp default_path do
    case {Polianka.Config.get(:host_sock), System.get_env("XDG_RUNTIME_DIR")} do
      {path, _} when is_binary(path) and path != "" -> {Path.expand(path), false}
      {_, xdg} when is_binary(xdg) and xdg != "" -> {Path.join(xdg, "polianka-host.sock"), false}
      _ -> {"/tmp/polianka-host-#{Listener.my_uid()}/host.sock", true}
    end
  end

  @doc """
  The launch token of `run` (issued on first call, then reused), recording its topic and hub
  session: `{:ok, token}`, or `{:error, :not_running}` when the host link is off.
  """
  @spec issue(Path.t(), String.t() | nil, String.t() | nil) :: {:ok, String.t()} | {:error, :not_running}
  def issue(run, topic_id, session_id), do: Registry.issue(run, topic_id, session_id)

  @doc "Forgets `run`'s token and state (after the run is reaped)."
  @spec revoke(Path.t()) :: :ok
  defdelegate revoke(run), to: Registry

  @doc "The link entry of `run` (token, topic, session, connection, reported state), or nil."
  @spec lookup(Path.t()) :: Registry.entry() | nil
  defdelegate lookup(run), to: Registry

  @doc "All link entries, connected or not."
  @spec list() :: [Registry.entry()]
  defdelegate list(), to: Registry

  @doc "Whether `run`'s jcode supervisor is connected now."
  @spec connected?(Path.t()) :: boolean
  def connected?(run) do
    case lookup(run) do
      %{conn: pid} when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  @doc """
  Asks `run`'s jcode supervisor to stop (`jcode.stop`, `reason` one of `:topic_closed`,
  `:hub_stop`, `:user`) and waits up to `timeout` ms for its reply: `:ok`,
  `{:error, :not_connected}`, `{:error, :timeout}`, `{:error, :closed}` or `{:error, {code, msg}}`.
  """
  @spec stop(Path.t(), atom | String.t(), timeout) :: :ok | {:error, term}
  def stop(run, reason \\ :user, timeout \\ @timeout) do
    with {:ok, _} <- request(run, "jcode.stop", %{"reason" => to_string(reason)}, timeout), do: :ok
  end

  @doc "Stops every connected run of `topic_id` in parallel: `[{run, result}]` (results as `stop/3`)."
  @spec stop_topic(String.t(), atom | String.t(), timeout) :: [{Path.t(), :ok | {:error, term}}]
  def stop_topic(topic_id, reason \\ :topic_closed, timeout \\ @timeout) do
    runs = for %{topic_id: ^topic_id, run: run} <- list(), connected?(run), do: run

    runs
    |> Task.async_stream(&{&1, stop(&1, reason, timeout)}, timeout: timeout + 2_000, on_timeout: :kill_task)
    |> Enum.zip(runs)
    |> Enum.map(fn
      {{:ok, res}, _run} -> res
      {{:exit, _}, run} -> {run, {:error, :timeout}}
    end)
  end

  @doc """
  The tasks `run`'s jcode supervisor runs (`work.list`, optionally of one session):
  `{:ok, [task_status]}` (maps as the protocol's `TaskStatus`) or an error as `stop/3`.
  """
  @spec work(Path.t(), keyword) :: {:ok, [map]} | {:error, term}
  def work(run, opts \\ []) do
    body = if s = opts[:session_id], do: %{"session_id" => s}, else: %{}

    with {:ok, %{"tasks" => tasks}} <- request(run, "work.list", body, Keyword.get(opts, :timeout, @timeout)),
         do: {:ok, tasks}
  end

  defp request(run, type, body, timeout) do
    case lookup(run) do
      %{conn: pid} when is_pid(pid) -> Conn.request(pid, type, body, timeout)
      _ -> {:error, :not_connected}
    end
  end

  @doc """
  The environment and sandbox additions a launch of `run` needs when the host link runs and an
  executable `:jcode_supervisor` binary is configured: `{:ok, env, binds}` (`binds` the paths the
  sandbox must see: the socket directory and the supervisor release) or `:off`.

  The token never goes into the environment (the api bridge's environ is readable by every process
  of the sandbox): it is written 0600 to `<run>/host.token` and the env names that file in
  `POLIANKA_HOST_TOKEN_FILE`; jcode's supervisor reads it once and deletes it.
  """
  @spec launch_link(Path.t(), String.t() | nil, String.t() | nil) ::
          {:ok, [{String.t(), String.t()}], %{sock_dir: Path.t(), release: Path.t()}} | :off
  def launch_link(run, topic_id, session_id) do
    with %{bin: bin, sock: sock} = binds <- link_binds(),
         {:ok, token} <- issue(run, topic_id, session_id),
         {:ok, file} <- write_token(run, token) do
      env =
        [
          {"JCODE_SUPERVISOR_BIN", bin},
          {"POLIANKA_HOST_SOCK", sock},
          {"POLIANKA_HOST_TOKEN_FILE", file},
          {"POLIANKA_TOPIC_ID", topic_id},
          {"POLIANKA_HUB_SESSION", session_id}
        ]
        |> Enum.filter(fn {_k, v} -> is_binary(v) and v != "" end)

      {:ok, env, Map.take(binds, [:sock_dir, :release])}
    else
      _ -> :off
    end
  end

  @doc "The file a linked launch of `run` reads its token from."
  @spec token_file(Path.t()) :: Path.t()
  def token_file(run), do: Path.join(run, "host.token")

  # a supervisor that can't run would leave Rust unsupervised with the token file in reach
  defp executable?(bin) do
    case File.stat(bin) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp write_token(run, token) do
    file = token_file(run)
    tmp = file <> ".tmp"

    with :ok <- File.mkdir_p(run),
         :ok <- Raw.write(:secret, tmp, token),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- Raw.rename(:secret, tmp, file) do
      {:ok, file}
    else
      err ->
        Logger.warning("host link: could not write the token file of #{run}: #{inspect(err)}")
        :error
    end
  end

  @doc """
  What a linked launch binds into the sandbox, without issuing a token: `%{bin, sock, sock_dir,
  release}`, or nil when the host link is off or no executable `:jcode_supervisor` is configured.
  """
  @spec link_binds() :: %{bin: Path.t(), sock: Path.t(), sock_dir: Path.t(), release: Path.t()} | nil
  def link_binds do
    with bin when is_binary(bin) and bin != "" <- Polianka.Config.get(:jcode_supervisor),
         true <- enabled?(),
         bin = Path.expand(bin),
         true <- executable?(bin) do
      sock = sock_path()
      %{bin: bin, sock: sock, sock_dir: Path.dirname(sock), release: release_root(bin)}
    else
      _ -> nil
    end
  end

  # a release binary lives in <release>/bin/<name>: the sandbox needs the whole release (erts, lib)
  defp release_root(bin) do
    dir = Path.dirname(bin)
    if Path.basename(dir) == "bin", do: Path.dirname(dir), else: dir
  end
end
