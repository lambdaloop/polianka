defmodule PoliankaWeb.Layouts do
  @moduledoc "Root and app layouts: the Python hub's base.html chrome (sidebar + mainwrap), served by LiveView."
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!doctype html>
    <html lang="en" data-theme="dark">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>{assigns[:page_title] || "polianka"}</title>
        <script>(function(){try{var t=localStorage.getItem('plk.theme');if(t)document.documentElement.dataset.theme=t;}catch(e){}})();</script>
        <link rel="icon" href="/static/favicon.svg" type="image/svg+xml" />
        <link rel="stylesheet" href="/static/core.css" />
        <link rel="stylesheet" href="/static/lv.css" />
        <script defer src="/assets/phoenix/phoenix.min.js"></script>
        <script defer src="/assets/lv/phoenix_live_view.min.js"></script>
        <script defer src="/static/app.js"></script>
      </head>
      <body>
        <a class="sr-only" href="#main">Skip to content</a>
        {@inner_content}
      </body>
    </html>
    """
  end

  slot :crumbs
  attr :mainclass, :string, default: ""
  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <div class="app">
      <aside class="side" id="side" aria-label="Topics and sessions">
        <div class="side-head">
          <a class="brand" href="/" aria-label="polianka home"><span class="mark" aria-hidden="true"></span><span class="brand-name">polianka</span></a>
          <span class="conn" role="status">reconnecting…</span>
        </div>
        <%!-- slot: side tree (topics/sessions), lane L3c / lead --%>
        <div class="side-tree" id="side-tree"></div>
      </aside>
      <div class="mainwrap">
        <header class="mtop"><span class="crumbs">{render_slot(@crumbs)}</span></header>
        <main class={"main #{@mainclass}"} id="main">{render_slot(@inner_block)}</main>
      </div>
    </div>
    <div id="plk-toasts" class="fb-toasts" aria-live="polite"></div>
    """
  end
end
