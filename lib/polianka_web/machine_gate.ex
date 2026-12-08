defmodule PoliankaWeb.MachineGate do
  @moduledoc """
  What a machine's pages endpoint (`PoliankaWeb.HomeEndpoint`, spec c15, lane L2) serves itself, as a plug in
  `:browser` and `:api_session` and a LiveView hook in `:authed` (a live navigation does not pass the plugs). A no-op on the hub.

    * `/` goes to the machine index (`/machine`); the home read API (`/home/api/read/:fun`) answers here
      (`PoliankaWeb.HomeReadController` refuses a session this machine does not serve);
    * a session page (`/n/:nid...`) of a topic this machine serves now (`Polianka.Machine.Pages.serves?/1`)
      is served here: its reads are the home reads of lane L (`PoliankaWeb.Read.Select`);
    * the topic page (`/t/:tid`, `/t/:tid/overview`) of a topic this machine serves now is served here too: its
      reads run in the topic's node (`PoliankaWeb.Read.HomeTopic` through `PoliankaWeb.Read.Select`);
    * a session or topic page of a homed topic whose node does not run is a quick 503 saying so (a live navigation
      goes to `/machine`, which marks the topic's node down): the hub would send it straight back;
    * everything else goes to the hub (`config :page_hub_url`): cross-topic pages, the other topic pages, and the
      pages of a topic after it moved away. The hub sends a moved topic on to its new home;
      the `from_home=<host>` query keeps the hub from sending the request straight back to this machine
      (`PoliankaWeb.HomeRedirect`).
  """
  @behaviour Plug
  import Plug.Conn
  alias Polianka.Machine.Pages
  alias PoliankaWeb.HomeEndpoint

  @local ["/machine", "/login", "/logout", "/offline", "/sw.js", "/manifest.webmanifest"]

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    if HomeEndpoint.machine?(conn), do: gate(conn), else: conn
  end

  defp gate(conn) do
    case route(conn.request_path, conn.path_params) do
      :pass -> conn
      {:to, url} -> conn |> Phoenix.Controller.redirect(external: url(url, conn.query_string)) |> halt()
      :none -> conn |> send_resp(404, "this machine does not serve that page") |> halt()
      {:down, tid} -> conn |> send_resp(503, "the node of topic #{tid} is not running on this machine") |> halt()
    end
  end

  @doc "LiveView hook: the same routing for a live navigation on a machine's socket."
  def on_mount(:default, _params, _session, socket) do
    if HomeEndpoint.machine?(socket),
      do: {:cont, Phoenix.LiveView.attach_hook(socket, :machine_gate, :handle_params, &params/3)},
      else: {:cont, socket}
  end

  defp params(params, uri, socket) do
    %URI{path: path, query: q} = URI.parse(uri)

    case route(path || "/", params) do
      :pass -> {:cont, socket}
      {:to, "/machine"} -> {:halt, Phoenix.LiveView.push_navigate(socket, to: "/machine")}
      {:to, url} -> {:halt, Phoenix.LiveView.redirect(socket, external: url(url, q || ""))}
      _ -> {:halt, Phoenix.LiveView.redirect(socket, to: "/machine")}
    end
  end

  @doc "`:pass`, `{:to, url}`, `{:down, topic}` or `:none` for a request to `path` on a machine (no query string)."
  def route("/", _), do: {:to, "/machine"}

  def route(path, params) do
    cond do
      path in @local or String.starts_with?(path, "/machine/") or String.starts_with?(path, "/home/api/") -> :pass
      String.starts_with?(path, "/n/") and is_binary(params["nid"]) -> session(Pages.lookup(params["nid"]), path)
      topic_page?(path, params["tid"]) -> session(homed(params["tid"]), path)
      true -> hub(path)
    end
  end

  defp session({:ok, tid}, path) do
    case Pages.serves(tid) do
      true -> :pass
      :down -> {:down, tid}
      false -> hub(path)
    end
  end

  defp session({:down, tid}, _path), do: {:down, tid}
  defp session(nil, path), do: hub(path)
  defp session(:none, path), do: hub(path)

  # the topic page itself (manager redirect and overview); its other pages read cross-node data the hub holds
  defp topic_page?(path, tid) when is_binary(tid),
    do: path in ["/t/#{tid}", "/t/#{tid}/", "/t/#{tid}/overview", "/t/#{tid}/overview/"]

  defp topic_page?(_, _), do: false

  defp homed(tid), do: if(tid in Pages.topics(), do: {:ok, tid})

  defp hub(path) do
    case Polianka.Config.get(:page_hub_url) do
      h when is_binary(h) and h != "" -> {:to, String.trim_trailing(h, "/") <> path}
      _ -> :none
    end
  end

  defp url("/machine", _), do: "/machine"
  defp url(url, ""), do: url <> "?from_home=" <> URI.encode_www_form(Pages.host() || "")
  defp url(url, q), do: url <> "?" <> q <> "&from_home=" <> URI.encode_www_form(Pages.host() || "")
end
