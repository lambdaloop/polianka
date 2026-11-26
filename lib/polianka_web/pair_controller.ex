defmodule PoliankaWeb.PairController do
  @moduledoc """
  `/pair` approve page (TS hub web/pair.py + templates/pair.html). A pi host ran `/polianka login`, got a code
  from `POST /api/pair/start` and polls `/api/pair/poll`; a logged-in user opens `/pair/<code>` (or `/pair?code=`),
  sees host alias, machine, client ip and requested scope, and approves or denies. Approve marks the pairing
  approved in `HostStore`; the host's next poll claims the token. Routes sit behind `:browser` + `:login_required`.
  """
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.ExtHttp.HostStore.PairError

  @scope "host token: list topics/projects, archive and rename topics and sessions, fetch blobs, upload eval runs"

  def index(conn, p), do: page(conn, blank(p["code"]), blank(p["done"]))
  def show(conn, %{"code" => code} = p), do: page(conn, code, blank(p["done"]))

  def approve(conn, %{"code" => code}), do: decide(conn, code, true)
  def deny(conn, %{"code" => code}), do: decide(conn, code, false)

  defp decide(conn, code, approve?) do
    via = "web:#{get_session(conn, :user) || "?"}"
    r = HostStore.decide(code, approve?, via)
    redirect(conn, to: "/pair/#{r["code"]}?done=#{r["state"]}")
  rescue
    e in PairError -> conn |> put_status(e.status) |> page(code, nil, e.detail)
  end

  defp page(conn, code, done, err \\ nil) do
    match = code && HostStore.find(code)
    # the matched request first, then the rest of the queue
    pending = queue(HostStore.pending(), match)

    csrf = Plug.CSRFProtection.get_csrf_token()

    notes = notes(code, match, done, err)

    cards =
      case pending do
        [] -> ~s|<p class="muted">No pending pairing requests.</p>|
        ps -> Enum.map_join(ps, &card(&1, match, csrf))
      end

    html(conn, shell(code, notes, cards))
  end

  defp shell(code, notes, cards) do
    """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Pair a host · polianka</title>
    <link rel="stylesheet" href="#{PoliankaWeb.Assets.url("core.css")}">
    <style>
      .pair-wrap{max-width:40rem;margin:var(--s4,1rem) auto;padding:0 var(--s3,.75rem)}
      .pair-code{font-family:var(--mono);font-size:1.25em;letter-spacing:.05em}
      .pair-match{border-left:4px solid var(--amber)}
      .pair-actions{display:flex;gap:var(--s2,.5rem);flex-wrap:wrap;margin-top:var(--s3,.75rem)}
      .pair-actions form{flex:1 1 8rem}.pair-actions button{width:100%;min-height:2.75rem}
      .pair-kv{display:grid;grid-template-columns:auto 1fr;gap:.2rem .8rem;margin:.5rem 0}
      .pair-kv dt{color:var(--muted)}.pair-kv dd{margin:0;overflow-wrap:anywhere}
      .ok{color:var(--green-fg,var(--green))}
    </style></head><body><main class="pair-wrap">
    <p class="small"><a href="/">← hub</a></p>
    <h2>Pair a pi host</h2>
    <p class="small muted">A pi on a workstation ran <code>/polianka login</code> and shows a code. Approve it here
    and that pi receives a host token.</p>
    #{Enum.join(notes)}
    #{cards}
    <form method="get" action="/pair" class="row"><input type="text" name="code" placeholder="ABCD-2345"
      value="#{esc(code || "")}" style="max-width:10em" autocapitalize="characters"> <button class="btn">Look up code</button></form>
    </main></body></html>
    """
  end

  defp queue(pending, match) do
    if match && match["state"] == "pending",
      do: [match | Enum.reject(pending, &(&1["id"] == match["id"]))],
      else: pending
  end

  defp notes(code, match, done, err) do
    [
      done &&
        ~s|<p class="ok">Request #{esc(done)}.#{if done == "approved", do: " The host picks up its token on its next poll.", else: ""}</p>|,
      err && ~s|<p class="warn">#{esc(err)}</p>|,
      code && !match && ~s|<p class="warn">No pairing request with code <code>#{esc(code)}</code>.</p>|,
      match && match["state"] != "pending" && !done &&
        ~s|<p class="warn">Request <code>#{esc(match["code"])}</code> is #{esc(match["state"])}.</p>|
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp card(p, match, csrf) do
    cls = if match && match["id"] == p["id"], do: " pair-match", else: ""

    warn =
      if p["alias_has_token"],
        do:
          ~s|<p class="small warn">Host #{esc(p["host_alias"])} already has a token: approving replaces it (the old token stops working).</p>|,
        else: ""

    """
    <div class="card pair-req#{cls}" id="pair-#{esc(p["id"])}">
    <div><strong class="pair-code">#{esc(p["code"])}</strong></div>
    <dl class="pair-kv small">
      <dt>host</dt><dd><strong>#{esc(p["host_alias"])}</strong></dd>
      <dt>machine</dt><dd>#{esc(p["hostname"] || "?")}</dd>
      <dt>from</dt><dd>#{esc(p["client_ip"] || "?")}</dd>
      <dt>scope</dt><dd>#{@scope}</dd>
      <dt>expires</dt><dd>#{esc(p["expires_at"])}</dd>
    </dl>
    #{warn}
    <div class="pair-actions">
      <form method="post" action="/pair/#{esc(p["code"])}/approve"><input type="hidden" name="_csrf_token" value="#{csrf}"><button class="btn primary">Approve</button></form>
      <form method="post" action="/pair/#{esc(p["code"])}/deny"><input type="hidden" name="_csrf_token" value="#{csrf}"><button class="btn">Deny</button></form>
    </div></div>
    """
  end

  defp blank(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: String.trim(s))
  defp blank(_), do: nil

  defp esc(s), do: s |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
