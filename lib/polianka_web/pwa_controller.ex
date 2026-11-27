defmodule PoliankaWeb.PwaController do
  @moduledoc """
  Installable-app files (parity rows 124/125): `/sw.js` (the service worker, served from the root so its scope is the
  whole site, with its VERSION and app-shell list filled in), `/manifest.webmanifest` and `/offline`.
  All public (no login): the browser fetches them without the session in some cases (install, update check).
  """
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn

  @shell_css ~w(core.css lv.css shell.css cards.css jobs.css start_card.css ptable.css status.css decisions.css pop.css sidebar.css)
  @shell_js ~w(nav.js stepfold.js app.js jobs.js start_card.js attach.js presence.js mermaid.js lightbox.js pop.js modal.js
    assets_reload.js keys.js pwa.js vega.js)

  @doc "The app shell: versioned static urls the worker pre-caches."
  def shell do
    ["/assets/phoenix/phoenix.min.js", "/assets/lv/phoenix_live_view.min.js"] ++
      Enum.map(@shell_css ++ @shell_js ++ ~w(favicon.svg icon-192.png), &PoliankaWeb.Assets.url/1)
  end

  @doc "Changes with any shell file, so a deploy installs a new worker and drops the old caches."
  def version do
    :crypto.hash(
      :md5,
      Enum.join(shell(), "\n") <> PoliankaWeb.Assets.vsn("sw.js") <> PoliankaWeb.Assets.vsn("offline.html")
    )
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end

  def sw(conn, _params) do
    body =
      case File.read(Path.join(PoliankaWeb.Assets.static_dir(), "sw.js")) do
        {:ok, js} ->
          js |> String.replace("__VERSION__", version()) |> String.replace("__SHELL__", JSON.encode!(shell()))

        _ ->
          ""
      end

    conn
    |> put_resp_content_type("text/javascript")
    |> put_resp_header("cache-control", "no-cache")
    |> put_resp_header("service-worker-allowed", "/")
    |> send_resp(200, body)
  end

  def manifest(conn, _params), do: file(conn, "manifest.webmanifest", "application/manifest+json")
  def offline(conn, _params), do: file(conn, "offline.html", "text/html")

  defp file(conn, name, type) do
    case File.read(Path.join(PoliankaWeb.Assets.static_dir(), name)) do
      {:ok, bin} ->
        conn |> put_resp_content_type(type) |> put_resp_header("cache-control", "no-cache") |> send_resp(200, bin)

      _ ->
        send_resp(conn, 404, "")
    end
  end
end
