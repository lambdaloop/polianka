defmodule PoliankaWeb.ChatRedesignTest do
  @moduledoc "The session chat page redesign (mockup v37), one describe per slice."
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  describe "frame and font" do
    test "Noto Sans ships with the app, loads with swap and is the font of every text" do
      for w <- ~w(400 600) do
        bin = File.read!("priv/static/fonts/noto-sans-#{w}.woff2")
        assert <<"wOF2", _::binary>> = bin
        assert byte_size(bin) < 60_000
      end

      css = File.read!("priv/static/core.css")

      assert css =~
               ~r/@font-face\{font-family:"Noto Sans";[^}]*font-display:swap;src:url\(fonts\/noto-sans-400\.woff2\)/

      assert css =~ ~s(--font:"Noto Sans",system-ui,sans-serif;)
      refute css =~ "font-family:Inter"
      assert css =~ "--serif:var(--font)"
    end

    test "no tab bar on top: the page links live in the sidebar, Needs you only as its pill" do
      html =
        rendered_to_string(
          PoliankaWeb.Layouts.app(%{
            side: [],
            cur_topic: nil,
            tab: :table,
            mainclass: "",
            crumbs: [],
            inner_block: [%{__slot__: :inner_block, inner_block: fn _, _ -> "body" end}],
            __changed__: nil
          })
        )

      refute html =~ "attn-tabs"
      refute html =~ ~s(id="side-strip")
      assert html =~ ~s(id="drawer-btn")
      assert html =~ ~r/<a href="\/table" class="on"/
      assert html =~ ~s(id="sbfold")
    end
  end

  describe "header" do
    test "one title row: phone drawer button, `topic / name` with the status dot, no crumb row" do
      html =
        rendered_to_string(
          PoliankaWeb.Components.PageHead.head(%{
            title: "chat-redesign",
            status: "working",
            topic: %{name: "polianka", href: "/t/t_1"},
            tabs: [%{id: "tab-chat", label: "Chat", on: true, href: "/n/n_1"}],
            main: [],
            side: [],
            inner_block: [],
            __changed__: nil
          })
        )

      assert html =~ ~s(data-drawer-open)

      assert html =~
               ~r/<a class="ttopic" href="\/t\/t_1">polianka<\/a><span class="tsep">\/<\/span><span class="dot h-dot s-working"/

      assert html =~ ~s(<span class="tname">chat-redesign</span>)
      refute html =~ "rp-crumb"
    end

    test "on a phone the title row hides on scroll down and the header is the top bar" do
      css = File.read!("priv/static/core.css")
      assert css =~ "body.hdhide .main .phd>.shead{display:none}"
      assert css =~ "body:has(.main .shead-wrap.phd) .mtop{display:none}"
      js = File.read!("priv/static/chat_ui.js")
      assert js =~ "hdhide"
      assert File.read!("lib/polianka_web/components/layouts.ex") =~ ~s|Assets.url("chat_ui.js")|
    end
  end
end
