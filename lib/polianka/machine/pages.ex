defmodule Polianka.Machine.Pages do
  @moduledoc """
  Pages served by a topic's home (spec c15, lane L2), as a child of the machine agent: one web endpoint per
  machine (`PoliankaWeb.HomeEndpoint`, the same router and LiveViews as the hub) for every topic this machine
  homes (a `<topics_dir>/<id>/topic.db`). This OS process never opens a topic.db: the topic node holds it under
  an exclusive lock. Every read and send of a homed topic is one call into its node over the node's `cli.sock`
  (`call/3`, the `page` verb, `Polianka.Machine.Pages.Node`), answered from the node's own store and tables, so
  nothing is folded here and a send is written by the node. A node that does not run answers `{:error,
  :node_down}` at once (nothing listens on its socket), and the page says so.

    * `Polianka.Machine.Pages.Readers` keeps the list of homed topics (rescanned every 5 s), the session -> topic
      cache, and a hint per watched topic: it asks the topic's node for its view seq and last event seq
      (`config :machine_pages_hint_ms`, 100 ms) and broadcasts `{:page_tick, :hint, topic}` on `hint_topic/1` when
      they moved, so an open session page pulls at once instead of on its 2 s timer.
    * `PoliankaWeb.HomeEndpoint` listens on `config :polianka, :machine_pages_port` (default 4410).
    * the endpoint's url is written to `<topics_dir>/page_address` and rewritten on every rescan; a topic node's
      `Polianka.Pages.Reconciler` takes it as the address of its `page` seen record only while it is fresh
      (`published/1`), so a killed machine agent stops being named within `address_ttl_ms/0`.

  On where a machine agent runs unless `config :polianka, :machine_pages, false`; a topic is served here only while it
  has not moved away (`serves?/1`), else this endpoint sends every request back to the hub. Served here: session
  pages (`/n/:nid`), the topic page (`/t/:tid`, `/t/:tid/overview`, read in the node: `PoliankaWeb.Read.HomeTopic`)
  and `/machine`; the other topic pages and the cross-topic pages stay on the hub.
  """
  use Supervisor

  require Logger

  alias Polianka.Machine.Pages.Readers
  alias Polianka.Records.Store

  @table Readers.table()
  # a found session's topic is trusted this long, so a wrong answer heals without a restart
  @found_ms 60_000

  @doc "Whether the machine agent starts the pages endpoint."
  def on?, do: Polianka.Config.get(:machine_pages) == true

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    dir = Keyword.get_lazy(opts, :topics_dir, &topics_dir/0)

    children =
      [{Readers, topics_dir: dir, host: Keyword.get(opts, :host)}] ++
        if Keyword.get(opts, :endpoint, true),
          do: [
            {PoliankaWeb.HomeEndpoint, []},
            %{id: :address, start: {__MODULE__, :publish, [dir]}, restart: :temporary}
          ],
          else: []

    configure_endpoint(opts)
    Supervisor.init(children, strategy: :rest_for_one)
  end

  @doc "The topics dir of this machine (`config :machine_topics_dir`, `POLIANKA_TOPICS_DIR`, the node default)."
  def topics_dir do
    Polianka.Config.get(:machine_topics_dir) || System.get_env("POLIANKA_TOPICS_DIR") ||
      Polianka.TopicNode.Boot.config()[:topics_dir]
  end

  @doc "True while the readers run in this BEAM."
  def running?, do: :ets.whereis(@table) != :undefined

  @doc "The topics this machine homes (a `topic.db` under the topics dir), sorted."
  def topics, do: if(running?(), do: :ets.select(@table, [{{{:db, :"$1"}, :_}, [], [:"$1"]}]) |> Enum.sort(), else: [])

  @doc """
  Runs `op` in the topic node of homed topic `tid` (`Polianka.Machine.Pages.Node`, the `page` verb of its
  `cli.sock`): `{:ok, term}`, `{:error, :node_down}` (no node listens on the socket, or it did not answer within
  `call_ms/0`), `{:error, :not_homed}`, or `{:error, why}`. This BEAM never opens a topic's `topic.db`: the node
  holds it under an exclusive lock, and the node's tables are the topic's rows now.
  """
  def call(tid, op, timeout \\ call_ms()) do
    case running?() && is_binary(tid) && :ets.lookup(@table, {:db, tid}) do
      [{_, path}] -> request(Path.join(Path.dirname(path), "cli.sock"), op, timeout)
      _ -> {:error, :not_homed}
    end
  end

  @doc "How long one call into a topic node may take (`config :machine_pages_call_ms`)."
  def call_ms, do: Polianka.Config.get(:machine_pages_call_ms)

  defp request(path, op, timeout) do
    line = line(op)
    until = System.monotonic_time(:millisecond) + timeout

    case :gen_tcp.connect({:local, path}, 0, [:binary, active: false, packet: :raw], min(timeout, 500)) do
      {:ok, s} ->
        try do
          with :ok <- :gen_tcp.send(s, line <> "\n"), {:ok, bin} <- recv(s, [], until), do: decode(bin)
        after
          :gen_tcp.close(s)
        end

      {:error, _} ->
        {:error, :node_down}
    end
  end

  # the node closes the connection after its one reply line
  defp recv(s, acc, until) do
    case :gen_tcp.recv(s, 0, max(until - System.monotonic_time(:millisecond), 0)) do
      {:ok, b} -> recv(s, [acc | b], until)
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, :timeout} -> {:error, :node_down}
      {:error, why} -> {:error, why}
    end
  end

  defp decode(bin) do
    case JSON.decode(bin) do
      {:ok, %{"ok" => true, "term" => t}} -> {:ok, t |> Base.decode64!() |> :erlang.binary_to_term()}
      {:ok, %{"error" => e}} -> {:error, {:node, e}}
      _ when bin == "" -> {:error, :node_down}
      _ -> {:error, {:node, :bad_reply}}
    end
  end

  @doc """
  The homed topic a session belongs to (asked of each homed topic's node), or nil. Cached; a miss is kept 5 s
  and swept by the next rescan, and the cache holds at most 10,000 sessions (`Readers`).
  """
  def topic_of(nid) do
    case lookup(nid) do
      {:ok, tid} -> tid
      _ -> nil
    end
  end

  @doc """
  `{:ok, topic}` for a session of a homed topic, `{:down, topic}` when it was not found but a homed topic's node
  does not run (it may be that one's: the page says so instead of sending the request away), or `:none`.
  """
  def lookup(nid) when is_binary(nid) do
    now = System.monotonic_time(:millisecond)

    case running?() && :ets.lookup(@table, {:nid, nid}) do
      [{_, tid, at}] when is_binary(tid) and now - at < @found_ms -> {:ok, tid}
      [{_, nil, at}] when now - at < 5_000 -> :none
      false -> :none
      _ -> find(nid, now)
    end
  end

  def lookup(_), do: :none

  defp find(nid, now) do
    res =
      Enum.reduce_while(topics(), :none, fn t, acc ->
        case call(t, {:has_session, nid}) do
          {:ok, true} -> {:halt, {:ok, t}}
          {:ok, false} -> {:cont, acc}
          {:error, why} -> {:cont, down(t, why, acc)}
        end
      end)

    case res do
      {:ok, t} -> :ets.insert(@table, {{:nid, nid}, t, now})
      :none -> :ets.insert(@table, {{:nid, nid}, nil, now})
      {:down, _} -> :ok
    end

    res
  end

  defp down(t, :node_down, :none), do: {:down, t}
  defp down(t, why, acc), do: tap(acc, fn _ -> log(t, why) end)

  @doc false
  def log(_t, :node_down), do: :ok
  def log(t, why), do: Logger.warning("machine pages: topic #{t} node call failed: #{inspect(why, limit: 5)}")

  @doc """
  True when this machine serves `tid`'s pages now (`serves/1` is `true`).
  """
  def serves?(tid), do: serves(tid) == true

  @doc """
  Whether this machine serves `tid`'s pages now: it homes the topic and the topic was not moved to another machine
  (lane H's `topic_home` record names another home), asked of the topic's
  node; `:down` when the node does not answer. A yes or no is cached `serves_ms/0` (1 s), so the gate and the
  reads of one page ask once.
  """
  def serves(tid) do
    now = System.monotonic_time(:millisecond)
    ttl = serves_ms()

    case running?() && :ets.lookup(@table, {:serves, tid}) do
      [{_, v, at}] when now - at < ttl ->
        v

      false ->
        false

      _ ->
        case call(tid, {:serves, host()}) do
          {:ok, v} ->
            :ets.insert(@table, {{:serves, tid}, v == true, now})
            v == true

          {:error, :node_down} ->
            :down

          {:error, why} ->
            log(tid, why)
            false
        end
    end
  end

  @doc "`serves/1` on a store of the topic, for this machine `host` (run in the topic node, uncached)."
  def serves_in?(st, tid, host \\ host()), do: not moved?(st, tid, host)

  @doc "How long a `serves?/1` answer is kept (`config :machine_pages_serves_ms`)."
  def serves_ms, do: Polianka.Config.get(:machine_pages_serves_ms)

  @doc "The PubSub topic a homed topic's change hints go out on (`Polianka.Machine.Pages.Readers`)."
  def hint_topic(tid), do: "machine_pages:" <> tid

  @doc """
  The PubSub topic every homed topic's hints also go out on, as `{:machine_hint, topic}` (the sidebar: it shows
  all topics). While it has a subscriber the readers poll every homed topic.
  """
  def any_hint_topic, do: "machine_pages:any"

  defp moved?(st, tid, host) do
    case Store.get(st, "topic_home", tid, "wanted") do
      %{data: %{"home" => h}} when is_binary(h) and h != "" -> h != host
      _ -> false
    end
  end

  @doc "This machine's host name (as the machine agent)."
  def host, do: Readers.host() || Polianka.Machine.Agent.host()

  @doc "The url the endpoint serves at, or nil when it does not run."
  def address do
    if Process.whereis(PoliankaWeb.HomeEndpoint), do: PoliankaWeb.HomeEndpoint.url()
  catch
    kind, reason -> Polianka.Safe.fallback(:pages_address, kind, reason, nil)
  end

  @doc "The page address file the topic nodes of `dir` read (`Polianka.Pages.Reconciler`)."
  def address_file(dir), do: Path.join(dir, "page_address")

  @doc "How old the address file may be before a topic node ignores it (`config :machine_pages_address_ttl_ms`)."
  def address_ttl_ms, do: Polianka.Config.get(:machine_pages_address_ttl_ms)

  @doc """
  The address a machine agent published in `dir`, or nil when there is none or it was not rewritten within
  `address_ttl_ms/0` (the agent was killed: `Readers.terminate/2` never ran).
  """
  def published(dir) do
    path = address_file(dir)

    with {:ok, %File.Stat{mtime: m}} <- File.stat(path, time: :posix),
         true <- System.os_time(:second) - m <= div(address_ttl_ms(), 1000),
         {:ok, a} <- File.read(path),
         a when a != "" <- String.trim(a) do
      a
    else
      _ -> nil
    end
  end

  @doc false
  # writes the endpoint's url for the topic nodes once the endpoint is up (a child returning :ignore), and again
  # on every rescan (`Readers`): the file's mtime is the agent's heartbeat
  def publish(dir) do
    with a when is_binary(a) <- address(), :ok <- File.mkdir_p(dir) do
      Polianka.Persist.Raw.write_replace!(:marker, address_file(dir), a)
    end

    :ignore
  end

  # The endpoint's config: the hub endpoint's (layouts, LiveView salt, pubsub) with this machine's listener and
  # the cookie key every paired machine shares (`:home_cookie_key`), so a hub session cookie verifies here.
  defp configure_endpoint(opts) do
    base = Polianka.Config.module_opts(PoliankaWeb.Endpoint)
    port = Keyword.get(opts, :port, Polianka.Config.get(:machine_pages_port))

    secret =
      Polianka.Config.get(:home_cookie_key) || base[:secret_key_base] ||
        Base.encode64(:crypto.strong_rand_bytes(48))

    own = [server: Keyword.get(opts, :server, true), http: [ip: {0, 0, 0, 0}, port: port], secret_key_base: secret]
    url = [url: [host: Keyword.get(opts, :url_host, host()), port: port]]
    keep = Keyword.drop(base, [:http, :https, :server, :url, :secret_key_base])

    cfg =
      keep
      |> Keyword.merge(own)
      |> Keyword.merge(url)
      |> Keyword.merge(Polianka.Config.module_opts(PoliankaWeb.HomeEndpoint))

    Polianka.Config.put_module_opts(PoliankaWeb.HomeEndpoint, cfg)
  end

  @doc false
  # the request line for one operation: JSON around the base64 of the term, whatever bytes the op carries
  def line(op), do: JSON.encode!(%{"verb" => "page", "call" => Base.encode64(:erlang.term_to_binary(op))})
end
