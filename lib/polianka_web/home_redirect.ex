defmodule PoliankaWeb.HomeRedirect do
  @moduledoc """
  On the hub: a GET of a topic's page (`/t/:tid...`, `/n/:nid...`) is sent to the topic's home (lane L, spec
  c15) once the home serves it: the `page` record's seen half is caught up, `"ok"` and names an address. Anything
  else (the home not caught up, an error, the address being this host) and the hub serves the page itself.

  The decision (`target/3`) reads only the hub's store; the plug adds the node -> topic lookup.
  """
  @behaviour Plug
  alias Polianka.Records.Store

  @kind "page"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "GET"} = conn, opts) do
    if Keyword.get(opts, :home?, &home?/0).() or PoliankaWeb.HomeEndpoint.machine?(conn),
      do: conn,
      else: redirect_home(conn, opts)
  end

  def call(conn, _opts), do: conn

  @doc "True on a topic node: it serves its own pages and never redirects."
  def home?, do: is_binary(PoliankaWeb.Read.Home.topic())

  defp redirect_home(conn, opts) do
    store = Keyword.get(opts, :store) || Polianka.Config.get(:page_hub_store)

    with serving when map_size(serving) > 0 <- serving(store),
         tid when is_binary(tid) <- topic(conn.path_params),
         true <- Map.has_key?(serving, tid),
         url when is_binary(url) <- target(store, tid, path(conn)),
         false <- same_host?(url, conn),
         false <- sent_back?(url, conn) do
      conn |> Phoenix.Controller.redirect(external: url) |> Plug.Conn.halt()
    else
      _ -> conn
    end
  end

  # a machine that no longer serves the topic (the topic moved) sent the request
  # here with `from_home=<its host>` (`PoliankaWeb.MachineGate`): never send it back to that machine
  defp sent_back?(url, conn) do
    from = Plug.Conn.fetch_query_params(conn).query_params["from_home"]
    is_binary(from) and from != "" and URI.parse(url).host == from
  end

  @doc """
  The url at the topic's home for `path` (a path with its query), or nil when the hub serves the page. A machine's
  pages endpoint (seen `scope: "topic"`) gets the session pages and the topic page (`/t/:tid`, `/t/:tid/overview`),
  not the other topic pages; one on an older release (`scope: "sessions"`) gets no topic page (`/t/...`).
  """
  @spec target(Store.store(), String.t(), String.t()) :: String.t() | nil
  def target(store, tid, path) do
    with %{seen: %{state: "ok", data: %{"address" => a}}} = pair when is_binary(a) and a != "" <-
           Store.pair(store, @kind, tid),
         true <- Store.caught_up?(pair),
         true <- serves?(pair.seen.data["scope"], tid, path) do
      String.trim_trailing(a, "/") <> path
    else
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:home_redirect_target, kind, reason, nil)
  end

  defp serves?(nil, _tid, _path), do: true
  defp serves?("sessions", _tid, path), do: not String.starts_with?(path, "/t/")

  defp serves?("topic", tid, path) do
    p = path |> String.split("?", parts: 2) |> hd() |> String.trim_trailing("/")
    not String.starts_with?(path, "/t/") or p in ["/t/#{tid}", "/t/#{tid}/overview"]
  end

  defp serves?(_, _tid, _path), do: false

  @serving_ttl_ms 5_000

  @doc """
  The topics whose home reports serving pages (`%{tid => true}`), read from the store at most once per
  #{@serving_ttl_ms} ms and kept in a persistent term: while no home serves (most GETs) a hub GET
  costs one term lookup, and a node route resolves its topic only when some home serves.
  """
  @spec serving(Store.store(), integer) :: map
  def serving(store, now \\ System.monotonic_time(:millisecond)) do
    case :persistent_term.get({__MODULE__, store}, nil) do
      {at, set} when now - at < @serving_ttl_ms ->
        set

      _ ->
        set = serving_now(store)
        :persistent_term.put({__MODULE__, store}, {now, set})
        set
    end
  end

  defp serving_now(store) do
    store
    |> Store.list(kind: @kind, half: "seen", states: ["ok"])
    |> Map.new(&{&1.id, true})
  catch
    kind, reason -> Polianka.Safe.fallback(:home_redirect_serving_now, kind, reason, %{})
  end

  @doc "The topic a page route names: its `tid`, or the topic of its `nid`; nil for any other route."
  @spec topic(map) :: String.t() | nil
  def topic(%{"tid" => tid}) when is_binary(tid), do: tid

  def topic(%{"nid" => nid}) when is_binary(nid) do
    case PoliankaWeb.Read.Topics.topic_of(nid, 500) do
      {:ok, tid} -> tid
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:home_redirect_topic, kind, reason, nil)
  end

  def topic(_), do: nil

  @doc false
  def path(%Plug.Conn{request_path: p, query_string: ""}), do: p
  def path(%Plug.Conn{request_path: p, query_string: q}), do: p <> "?" <> q

  defp same_host?(url, conn) do
    u = URI.parse(url)
    u.host == conn.host and (u.port || 80) == conn.port
  end
end
