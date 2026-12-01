defmodule Polianka.Host.Registry do
  @moduledoc """
  Host link registry: the in-memory tokens the hub issued to the jcode runs it launched, and the
  state each connected jcode supervisor reported (step 7, channel B of the jcode protocol).

  A token names one run (its `JCODE_RUNTIME_DIR`), its topic and its hub session. The identity of a
  connection comes only from the token its hello carries, never from the hello body. Tokens live
  in memory: a node restart forgets them, so a surviving jcode is refused and the reap backstop
  (kill and cgroup) takes over.

  Two public ETS tables (owned here, written only here) serve lock-free reads:
  `#{inspect(__MODULE__)}.Tokens` (`token -> run`) and `#{inspect(__MODULE__)}.Runs` (`run -> entry`).
  """
  use GenServer

  @tokens Module.concat(__MODULE__, Tokens)
  @runs Module.concat(__MODULE__, Runs)

  @typedoc "One run's link entry."
  @type entry :: %{
          run: Path.t(),
          token: String.t(),
          topic_id: String.t() | nil,
          session_id: String.t() | nil,
          conn: pid | nil,
          state: String.t() | nil,
          generation: non_neg_integer | nil,
          sessions: [String.t()],
          hello: map | nil,
          connected_at: integer | nil
        }

  # the registry only touches ETS and its own maps; a call that takes longer is a bug
  @call_ms 5_000

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Whether the registry runs (the host link is up)."
  @spec running?() :: boolean
  def running?, do: Process.whereis(__MODULE__) != nil

  @doc "Issues (or returns the already issued) token of `run`, recording its topic and hub session."
  @spec issue(Path.t(), String.t() | nil, String.t() | nil) :: {:ok, String.t()} | {:error, :not_running}
  def issue(run, topic_id, session_id) when is_binary(run) do
    if running?(),
      do: GenServer.call(__MODULE__, {:issue, run, topic_id, session_id}, @call_ms),
      else: {:error, :not_running}
  end

  @doc "Forgets `run` and its token (after a reap). The connection, if any, is left to close by itself."
  @spec revoke(Path.t()) :: :ok
  def revoke(run) do
    if running?(), do: GenServer.call(__MODULE__, {:revoke, run}, @call_ms), else: :ok
  end

  @doc "Binds the calling connection to the run of `token`: `{:ok, entry}` or `{:error, :unknown_token | :duplicate}`."
  @spec claim(term, map) :: {:ok, entry} | {:error, :unknown_token | :duplicate | :not_running}
  def claim(token, hello) do
    if running?(),
      do: GenServer.call(__MODULE__, {:claim, token, self(), hello}, @call_ms),
      else: {:error, :not_running}
  end

  @doc "Records an event (`jcode.state`, `session.opened`, `session.closed`) of the run the caller serves."
  @spec event(Path.t(), String.t(), map) :: :ok
  def event(run, type, body), do: GenServer.cast(__MODULE__, {:event, run, self(), type, body})

  @doc "The entry of `run`, or nil."
  @spec lookup(Path.t()) :: entry | nil
  def lookup(run) do
    case :ets.lookup(@runs, run) do
      [{^run, entry}] -> entry
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @doc "All entries."
  @spec list() :: [entry]
  def list do
    :ets.tab2list(@runs) |> Enum.map(&elem(&1, 1)) |> Enum.sort_by(& &1.run)
  rescue
    ArgumentError -> []
  end

  @impl true
  def init(_opts) do
    :ets.new(@tokens, [:named_table, :protected, :set, read_concurrency: true])
    :ets.new(@runs, [:named_table, :protected, :set, read_concurrency: true])
    {:ok, %{mons: %{}}}
  end

  @impl true
  def handle_call({:issue, run, topic, session}, _from, st), do: {:reply, {:ok, issue_token(run, topic, session)}, st}
  def handle_call({:revoke, run}, _from, st), do: {:reply, :ok, revoke_run(run, st)}

  def handle_call({:claim, token, pid, hello}, _from, st) do
    {reply, st} = claim_token(token, pid, hello, st)
    {:reply, reply, st}
  end

  defp issue_token(run, topic, session) do
    case lookup(run) do
      %{token: token} = e ->
        put(%{e | topic_id: topic || e.topic_id, session_id: session || e.session_id})
        token

      nil ->
        token = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
        :ets.insert(@tokens, {token, run})

        put(%{
          run: run,
          token: token,
          topic_id: topic,
          session_id: session,
          conn: nil,
          state: nil,
          generation: nil,
          sessions: [],
          hello: nil,
          connected_at: nil
        })

        token
    end
  end

  defp revoke_run(run, st) do
    case lookup(run) do
      nil ->
        st

      e ->
        :ets.delete(@tokens, e.token)
        :ets.delete(@runs, run)
        demonitor(st, e.conn)
    end
  end

  defp claim_token(token, pid, hello, st) do
    with true <- is_binary(token) || {:error, :unknown_token},
         [{^token, run}] <- :ets.lookup(@tokens, token),
         %{} = e <- lookup(run),
         true <- free?(e.conn, pid) || {:error, :duplicate} do
      st = st |> demonitor(e.conn) |> monitor(pid, run)

      e = %{
        e
        | conn: pid,
          state: "up",
          hello: Map.delete(hello, "token"),
          sessions: hello_sessions(hello),
          connected_at: System.system_time(:millisecond)
      }

      put(e)
      {{:ok, e}, st}
    else
      {:error, _} = err -> {err, st}
      _ -> {{:error, :unknown_token}, st}
    end
  end

  @impl true
  def handle_cast({:event, run, pid, type, body}, st) do
    case lookup(run) do
      %{conn: ^pid} = e -> put(apply_event(e, type, body))
      _ -> :ok
    end

    {:noreply, st}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _}, st) do
    {mon, mons} = Map.pop(st.mons, pid)
    run = with {r, _ref} <- mon, do: r

    case run && lookup(run) do
      %{conn: ^pid} = e -> put(%{e | conn: nil, state: "down"})
      _ -> :ok
    end

    Process.demonitor(ref, [:flush])
    {:noreply, %{st | mons: mons}}
  end

  defp apply_event(e, "jcode.state", %{"state" => s} = b),
    do: %{e | state: s, generation: Map.get(b, "generation", e.generation)}

  defp apply_event(e, "session.opened", %{"session_id" => id}) when is_binary(id),
    do: %{e | sessions: Enum.uniq(e.sessions ++ [id])}

  defp apply_event(e, "session.closed", %{"session_id" => id}), do: %{e | sessions: List.delete(e.sessions, id)}
  defp apply_event(e, _type, _body), do: e

  defp hello_sessions(%{"sessions" => list}) when is_list(list) do
    for s <- list, id = session_id(s), is_binary(id), do: id
  end

  defp hello_sessions(_), do: []

  defp session_id(%{"session_id" => id}), do: id
  defp session_id(id) when is_binary(id), do: id
  defp session_id(_), do: nil

  # a run takes one live connection: a reconnect is refused until the old one is gone
  defp free?(nil, _pid), do: true
  defp free?(pid, pid), do: true
  defp free?(old, _pid), do: not Process.alive?(old)

  defp put(e), do: :ets.insert(@runs, {e.run, e})

  # mons: conn pid => {run, monitor ref}
  defp monitor(st, pid, run) do
    ref = Process.monitor(pid)
    %{st | mons: Map.put(st.mons, pid, {run, ref})}
  end

  defp demonitor(st, nil), do: st

  defp demonitor(st, pid) do
    case Map.pop(st.mons, pid) do
      {{_run, ref}, mons} ->
        Process.demonitor(ref, [:flush])
        %{st | mons: mons}

      {_, mons} ->
        %{st | mons: mons}
    end
  end
end
