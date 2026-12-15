defmodule PoliankaWeb.ChatRedesignTest do
  @moduledoc "The session chat page redesign (mockup v37), one describe per slice."
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.CardPop
  alias PoliankaWeb.Components.PageHead
  alias PoliankaWeb.ReportLive.Components, as: RC
  alias PoliankaWeb.ReportLive.Model.Feed

  describe "frame and font" do
    test "the system font stack, with no bundled font or font-face" do
      css = File.read!("priv/static/core.css")
      assert css =~ ~s(--font:system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",sans-serif;)
      refute css =~ "@font-face"
      refute File.exists?("priv/static/fonts")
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
          PageHead.head(%{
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

    test "on a phone the header is the top bar and never hides on scroll" do
      css = File.read!("priv/static/core.css")
      refute css =~ "hdhide"
      assert css =~ "body:has(.main .shead-wrap.phd) .mtop{display:none}"
      js = File.read!("priv/static/chat_ui.js")
      refute js =~ "hdhide" or js =~ "addEventListener('scroll'"
      assert File.read!("lib/polianka_web/components/layouts.ex") =~ ~s|Assets.url("chat_ui.js")|
    end
  end

  describe "filters" do
    defp head(tab, dec) do
      rendered_to_string(
        PageHead.head(%{
          title: "s",
          tabs: [%{id: "tab-x", label: tab, on: true, href: "/n/n_1"}],
          main: [],
          side: [],
          dec: [%{inner_block: fn _, _ -> dec end}],
          inner_block: [],
          __changed__: nil
        })
      )
    end

    test "Claims and Decisions are two toggles in the Chat tabs row, with the open decisions count beside them" do
      html = head("Chat", "DECCHIP")
      refute html =~ "co-btn"

      assert html =~
               ~r/<span id="lvl" class="lvl" role="group"[^>]*>\s*<span id="lvl-b" class="lvl-b" phx-update="ignore">/

      assert html =~ ~s(data-l="co" aria-pressed="false")
      assert html =~ ~s(data-l="dc" aria-pressed="false")
      {i, _} = :binary.match(html, ~s(id="lvl"))
      {j, _} = :binary.match(html, "DECCHIP")
      assert i < j

      other = head("Research", "DECCHIP")
      refute other =~ ~s(id="lvl")
      assert other =~ ~r/class="sh-side">\s*DECCHIP/
    end

    test "the toggles are remembered per browser and the CSS hides the rest, empty day labels too" do
      js = File.read!("priv/static/chat_ui.js")
      assert js =~ "plk.co" and js =~ "plk.dc"
      assert js =~ "day-empty"
      assert File.read!("lib/polianka_web/components/layouts.ex") =~ "localStorage.getItem('plk.dc')"
      css = File.read!("priv/static/core.css")
      assert css =~ "html.dc:not(.co):has(#lvl) .tx .entry:not(.day):not(.ccard-ask)"
      assert css =~ "html.co.dc:has(#lvl) .tx .entry:not(.day):not(.ccard-ask):not(:has(.citem.res))"
      assert css =~ "html:is(.co,.dc):has(#lvl) .tx .entry.day.day-empty{display:none!important}"
    end

    test "Jump goes to a session's own open ask under its transcript, every other ask to its chat card" do
      alias PoliankaWeb.Components.Decisions
      assert Decisions.jump(%{"id" => "a1", "node" => "n_1"}, "n_1", false) == "#ask-a1"
      assert Decisions.jump(%{"id" => "a1", "node" => "n_2"}, "n_1", false) == "#cask-a1"
      assert Decisions.jump(%{"id" => "a1", "node" => "n_1"}, "n_1", true) == "#cask-a1"
    end
  end

  describe "transcript" do
    alias PoliankaWeb.SessionLive.Components, as: C

    test "a user bubble has no name line: its time sits under the text, local and with the full date on hover" do
      html =
        rendered_to_string(
          C.entry(%{
            id: "e-1",
            e: %{kind: "user", text: "hello there", ts: "2026-12-14T22:31:00Z", body: %{}},
            q: false,
            me: "s",
            nid: "n_1",
            __changed__: nil
          })
        )

      assert html =~ ~s(<span class="wn">Lili · </span>)
      assert html =~ ~s(<time class="muted lt" datetime="2026-12-14T22:31:00Z" data-f="hm">22:31</time>)
      css = File.read!("priv/static/core.css")
      assert css =~ ".session-grid .tx .entry.user .bubble>.who .wn{display:none}"
      assert css =~ ".session-grid .tx .entry.assistant[data-hm]::after{content:attr(data-hm);position:static"
      assert File.read!("priv/static/app.js") =~ ~S|querySelectorAll(".tx time.lt[datetime]:not([data-lt])")|
    end

    test "the task card is one line until tapped: Task, title, from Lili, when, Full task" do
      html =
        rendered_to_string(
          C.task_card(%{
            t: %{
              "task" => "## Task\nBuild the chat page",
              "title" => "chat",
              "mode" => "build",
              "at" => "2026-12-14T22:31:00Z"
            },
            nid: "n_1",
            node: nil,
            __changed__: nil
          })
        )

      assert html =~
               ~r/<div class="tc-h"><span class="tc-k">Task<\/span><b class="tc-ti">chat<\/b><span class="tc-from">from Lili<\/span><time class="tc-at lt"[^>]*data-f="wd">22:31<\/time><span class="tc-tap">Full task ▾<\/span><\/div>/

      assert html =~ ~s(<div class="tc-meta">build · default model</div>)
      assert File.read!("priv/static/core.css") =~ ".session-grid .tx .tcard:not([open]) .tc-goal"
    end

    test "days get a hairline label before their first row and the last day closes the chat" do
      js = File.read!("priv/static/stepfold.js")
      assert js =~ "function dayMarks(el)"
      assert js =~ ~S|n.classList.contains("day")|
      assert js =~ ~s("endday-")
      # today gets no date label: only earlier days do
      assert js =~ ~s|if (k === today) { lastHtml = ""; return; }|
      assert File.read!("lib/polianka_web/live/session_live.ex") =~ ~s(class="entry day endday" phx-update="ignore")
      css = File.read!("priv/static/core.css")

      assert css =~
               ".session-grid .tx .entry.day::before,.session-grid .tx .entry.day::after{content:\"\";flex:1;height:1px"

      assert css =~ ".session-grid .tx .entry.sf-line{display:inline-flex"
      # a thought keeps its dashed outline so it reads apart from tool rows
      assert css =~
               ".session-grid .tx .entry.thinking>summary{padding:4px 10px;min-height:28px;border:1px dashed var(--line)"

      # the steps line has no outline; the closing date hides while the session works
      assert css =~ "padding:2px 0;border:0;border-radius:0;font-size:var(--fs-1)"
      assert css =~ ".session-grid .tx:has(.cstat) .entry.day.endday{display:none}"
      assert css =~ ".session-grid .needs .card.ask{border-left:3px solid var(--amber)"
    end
  end

  describe "claim versions" do
    @posts [
      %{"id" => "p1", "node" => "s1", "takeaway" => "first", "level" => "fyi", "created_at" => "2026-12-01T10:00:00Z"},
      %{"id" => "p2", "node" => "s1", "takeaway" => "second", "level" => "fyi", "created_at" => "2026-12-01T11:00:00Z"}
    ]
    @results [
      %{
        "id" => "r1",
        "post" => "p1",
        "node" => "s1",
        "claim" => "halves error",
        "status" => "accepted",
        "created_at" => "2026-12-01T10:00:00Z"
      },
      %{
        "id" => "r2",
        "post" => "p2",
        "node" => "s1",
        "claim" => "only on held-out flies",
        "status" => "accepted",
        "supersedes" => "r1",
        "detail" => %{"version_kind" => "narrowed", "reason" => "train flies leak"},
        "created_at" => "2026-12-01T11:00:00Z"
      }
    ]

    defp versioned, do: Feed.chat_items(@posts, @results, [], only: "s1", versions: true)

    test "each version joins the chat at its own time; the older card stays at its version and says a newer one exists" do
      items = versioned() |> Enum.filter(&(&1[:cl] != nil))
      assert [%{id: "r1", at: "2026-12-01T10:00:00Z"} = v1, %{id: "r2"} = v2] = Enum.sort_by(items, & &1.at)
      assert v1.cl.posted == 1 and v1.cl.v == 2
      assert v2.cl.posted == 2
      assert RC.newer(v1) == "v1 · newer v2"
      assert RC.newer(v2) == nil
      # without the option there is one card per claim, at its newest version
      assert [%{id: "r2"}] =
               Feed.chat_items(@posts, @results, [], only: "s1")
               |> Enum.filter(&(&1[:cl] != nil))
    end

    test "the popup steps versions with up and down and keeps the chat card it opened from" do
      items = versioned()

      s = %Phoenix.LiveView.Socket{
        assigns: %{__changed__: %{}, cards: [], card_extra: items, card_pop: nil, card_here: nil}
      }

      {:halt, s} = CardPop.event("pop", %{"id" => "r2"}, s)
      assert s.assigns.card_here == "r2"
      {:halt, s} = CardPop.event("popkey", %{"key" => "ArrowDown"}, s)
      assert s.assigns.card_pop == "r1"
      assert s.assigns.card_here == "r2"
      {:halt, s} = CardPop.event("popkey", %{"key" => "ArrowDown"}, s)
      assert s.assigns.card_pop == "r1"
      {:halt, s} = CardPop.event("popkey", %{"key" => "ArrowUp"}, s)
      assert s.assigns.card_pop == "r2"
      assert File.read!("priv/static/pop.js") =~ "ArrowUp"
    end
  end

  describe "bottom and composer" do
    test "the context usage shows numbers and a small bar, no percent" do
      h =
        render_component(&PoliankaWeb.SessionLive.Header.ctx_usage/1,
          s: %{"context_tokens" => 212_000, "context_window" => 1_000_000},
          nid: "n1"
        )

      assert h =~ ~s(class="ctxu-t">212k / 1M) and h =~ "ctxu-b"
      refute h =~ "ctxu-p" or h =~ "21%</span>"
    end

    test "the assumed bar always stays (nothing hides on scroll)" do
      refute File.read!("priv/static/chat_ui.js") =~ "offbot"
      css = File.read!("priv/static/core.css")
      refute css =~ "offbot"
      assert css =~ ".sx-rows{box-sizing:border-box;width:100%;max-width:720px;margin:0 auto 6px;max-height:42vh"
      assert css =~ ".pend-after .bubble{opacity:1;background:transparent;border:1.5px dashed var(--accent)"
    end
  end

  describe "type scale" do
    test "five rem tokens, old names as aliases, a compact transcript and no hard pixel font sizes" do
      css = File.read!("priv/static/core.css")
      assert css =~ "--fs-1:.75rem;--fs-2:.875rem;--fs-3:.9375rem;--fs-4:1.1875rem;--fs-5:1.3125rem;"
      assert css =~ "--fs-xs:var(--fs-1);--fs-sm:var(--fs-1);--fs-ui:var(--fs-2);--fs-md:var(--fs-3)"
      assert css =~ ".session-grid>.tx{--fs-2:.8125rem;--fs-4:1.125rem;--fs-5:1.25rem}"
      assert css =~ "--fs-input:max(1rem,var(--fs-3))"

      for f <- Path.wildcard("priv/static/*.css") do
        text = File.read!(f)
        refute text =~ ~r/font-size:\s*[0-9.]+px/, "#{f} has a pixel font size"
        refute text =~ ~r/font:[^;}]*[0-9.]+px/, "#{f} has a pixel font shorthand"
        refute text =~ ~r/font-weight:\s*(300|500|550|650|700)\b/, "#{f} has a third weight"
      end
    end
  end

  describe "firefox phone header" do
    test "the chat page scrolls inside the main column in Firefox on phones, not the document" do
      css = File.read!("priv/static/core.css")
      js = File.read!("priv/static/chat_ui.js")
      layout = File.read!("lib/polianka_web/components/layouts.ex")
      assert layout =~ "/Android/.test(navigator.userAgent)&&/Firefox\\//.test(navigator.userAgent)"
      assert layout =~ "classList.add('ffa')"
      assert css =~ "html.ffa:has(.main>.phd) body{height:100%;overflow:hidden}"

      assert css =~
               "html.ffa .mainwrap>.main:has(>.phd){flex:none;height:100vh;height:100dvh;min-height:0;overflow-y:auto;"

      assert css =~ "html.ffa .mainwrap>.main:has(>.phd)>*{flex-shrink:0}"
      refute css =~ ".main .shead-wrap.phd{position:fixed"
      refute js =~ "--phd-h"
    end
  end

  describe "light theme" do
    test "rules that hard-code the dark palette get light counterparts from the theme tokens" do
      css = File.read!("priv/static/core.css")
      assert css =~ "[data-theme=light] :is(.qchat,.sessmain) .composer .box,"
      assert css =~ "background:var(--surface);border-color:var(--line-2)}"
      assert css =~ ".ht-node.unread>.ht-row .ht-name){color:var(--fg)}"
      assert css =~ "[data-theme=light] #at-chart .b0{stop-color:#ffffff}"
      js = File.read!("priv/static/attention.js")
      assert js =~ "var TCOL_L = ["
      assert js =~ ~s(dataset.theme === "light" ? TCOL_L : TCOL)
      assert js =~ ~s(class="b0")
    end
  end

  describe "bigger steps" do
    test "command text and thoughts read a step bigger than other quiet rows in the chat" do
      css = File.read!("priv/static/core.css")
      assert css =~ ".session-grid>.tx :is(.entry.tool,.entry.thinking){--fs-1:.8125rem;--fs-2:.875rem}"
    end
  end
end
