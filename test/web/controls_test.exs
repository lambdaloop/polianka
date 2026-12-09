defmodule PoliankaWeb.ControlsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.{ModelPicker, CompleteDialog, AdoptCard, SessionMenu, AccessEditor}

  defmodule Fake do
    # Calls run inside a Task (2 s cap); report to the test process via $callers.
    defp tell(msg), do: send(List.last(Process.get(:"$callers")), msg)
    def models("n_off"), do: {:error, "Topic offline: model switching needs the topic online."}

    def models(nid) do
      tell({:models, nid})

      {:ok,
       %{
         models: [
           %{provider: "anthropic", id: "claude-opus-4", name: "Opus 4", tier: "top"},
           %{"provider" => "openai", "id" => "gpt-5", "name" => "GPT-5", "reasoning" => false}
         ],
         default: "openai/gpt-5",
         default_thinking: "high"
       }}
    end

    def set_model(nid, m, t),
      do:
        (
          tell({:set_model, nid, m, t})
          {:ok, "c1"}
        )

    def complete("n_bad", _), do: {:error, "topic offline"}

    def complete(nid, opts),
      do:
        (
          tell({:complete, nid, opts})
          {:ok, "c2"}
        )

    def adopt(id, opts),
      do:
        (
          tell({:adopt, id, opts})
          {:ok, "c3"}
        )

    def reject_proposal(id, opts),
      do:
        (
          tell({:reject, id, opts})
          {:ok, "c4"}
        )

    def defer_proposal(id, opts),
      do:
        (
          tell({:defer, id, opts})
          {:ok, "c5"}
        )

    for op <- [:pause, :clear_queue, :send_now],
        do:
          def(unquote(op)(nid),
            do:
              (
                tell({unquote(op), nid})
                {:ok, "c"}
              )
          )

    def relaunch_root(tid),
      do:
        (
          tell({:relaunch_root, tid})
          {:ok, "c"}
        )

    def pause_all(tid, o \\ []),
      do:
        (
          tell({:pause_all, tid, o})
          {:ok, "c"}
        )

    def archive_topic(tid),
      do:
        (
          tell({:archive_topic, tid})
          {:ok, %{}}
        )

    def handoff(nid, w),
      do:
        (
          tell({:handoff, nid, w})
          {:ok, "c"}
        )

    def rename_topic(_tid, ""), do: {:error, :empty_name}

    def rename_topic(tid, n),
      do:
        (
          tell({:rename_topic, tid, n})
          {:ok, %{"name" => n}}
        )

    def answer_ask(id, ans),
      do:
        (
          tell({:answer_ask, id, ans})
          {:ok, "c"}
        )

    def set_access(nid, acc, opts) do
      if acc["commit"] and opts[:confirm_widen] != true,
        do: {:error, {:confirm_needed, "widens access (commits): confirm first", ["commits"]}},
        else:
          (
            tell({:set_access, nid, acc, opts})
            {:ok, "c"}
          )
    end

    for op <- [:abort, :resume, :kill, :reopen, :archive, :unarchive],
        do:
          def(unquote(op)(nid),
            do:
              (
                tell({unquote(op), nid})
                {:ok, "c"}
              )
          )
  end

  defp sock(mod, assigns) do
    {:ok, s} = mod.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = mod.update(assigns, s)
    s
  end

  defp html(mod, s),
    do: render_component(mod, Map.drop(s.assigns, [:__changed__, :myself, :flash]) |> Map.put(:id, s.assigns.id))

  @node %{id: "n_1", name: "worker-a", model: "claude-opus-4", thinking: "medium", status: "idle"}

  describe "ModelPicker" do
    test "row 4: once the model list is loaded the picker renders a form, closed it renders none" do
      s = sock(ModelPicker, %{id: "mp", node: @node, read: Fake, actions: Fake})
      refute html(ModelPicker, s) =~ ~s(id="mpf-mp")
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      assert html(ModelPicker, s) =~ ~s(id="mpf-mp")
    end

    test "a session with no model yet (before its first turn) renders a switchable chip, never a ?" do
      node = %{@node | model: "", thinking: nil}
      h = render_component(ModelPicker, id: "mp0", node: node, read: Fake, actions: Fake)
      refute h =~ "model?" or h =~ "model ?" or h =~ "· ?"
      assert h =~ "default thinking"
      s = sock(ModelPicker, %{id: "mp0", node: node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      assert_received {:models, "n_1"}
      {:noreply, _} = ModelPicker.handle_event("apply", %{"model" => "openai/gpt-5", "thinking" => "low"}, s)
      assert_received {:set_model, "n_1", "openai/gpt-5", "low"}
    end

    test "the thinking selector starts on the session's level, also an unlisted one, never on off" do
      sel = fn node ->
        s = sock(ModelPicker, %{id: "mpt", node: node, read: Fake, actions: Fake})
        {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
        {s, html(ModelPicker, s)}
      end

      {_, h} = sel.(%{@node | thinking: "max"})
      assert h =~ ~r/<option[^>]*value="max"[^>]*selected|<option[^>]*selected[^>]*value="max"/
      refute h =~ ~r/<option[^>]*value="off"[^>]*selected|<option[^>]*selected[^>]*value="off"/

      {s, h} = sel.(%{@node | thinking: nil})
      assert h =~ ~r/<option[^>]*value=""[^>]*selected|<option[^>]*selected[^>]*value=""/
      # Apply with the unchanged choice keeps the model's own level instead of sending an empty one
      {:noreply, _} = ModelPicker.handle_event("apply", %{"model" => "openai/gpt-5", "thinking" => ""}, s)
      assert_received {:set_model, "n_1", "openai/gpt-5", nil}
    end

    test "a session model with a provider prefix shows bare and marks its listed row as current" do
      node = %{@node | model: "claude:claude-opus-4"}
      h = render_component(ModelPicker, id: "mpc", node: node, read: Fake, actions: Fake)
      assert h =~ "claude-opus-4 · medium ▾"

      s = sock(ModelPicker, %{id: "mpc", node: node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      assert s.assigns.cur == "anthropic/claude-opus-4"
      h = html(ModelPicker, s)
      assert h =~ "Now: <b>claude-opus-4"
      refute h =~ "not in the available list"
    end

    test "chip renders, list loads on open, apply calls set_model" do
      h = render_component(ModelPicker, id: "mp", node: @node, read: Fake, actions: Fake)
      assert h =~ "claude-opus-4 · medium ▾"
      assert h =~ "skeleton"

      s = sock(ModelPicker, %{id: "mp", node: @node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      assert_received {:models, "n_1"}
      assert s.assigns.cur == "anthropic/claude-opus-4"
      h = html(ModelPicker, s)
      assert h =~ "Opus 4 · top"
      assert h =~ "GPT-5 · default"
      assert h =~ ~s(data-reasoning="0")
      assert h =~ "high · default"

      assert h =~
               ~r/<option[^>]*selected[^>]*value="anthropic\/claude-opus-4"|value="anthropic\/claude-opus-4"[^>]*selected/

      {:noreply, s} = ModelPicker.handle_event("apply", %{"model" => "openai/gpt-5", "thinking" => "low"}, s)
      assert_received {:set_model, "n_1", "openai/gpt-5", "low"}
      assert s.assigns.state == :pending
      # optimistic chip at once: the pick with a small marker, no state words
      h = html(ModelPicker, s)
      assert h =~ "gpt-5 · low" and h =~ "mp-applying"
      refute h =~ "switching to"
      # a busy session queues it for its next request: the chip keeps the pick until the row confirms
      q =
        ModelPicker.switched(
          s,
          {:ok, %{"model" => "openai/gpt-5", "level" => "low", "queued" => true, "applies" => "next_request"}}
        )

      assert q.assigns.state == :queued and html(ModelPicker, q) =~ "pending: applies after the running tool returns"
      {:ok, q} = ModelPicker.update(%{node: %{@node | model: "openai/gpt-5", thinking: "low"}}, q)
      assert q.assigns.state == :applied
      # the session row reporting the new model confirms it
      {:ok, s} = ModelPicker.update(%{node: %{@node | model: "openai/gpt-5", thinking: "low"}}, s)
      assert s.assigns.state == :applied
    end

    test "inside the composer form: no nested form, fields and Apply point at the outside shell form" do
      s = sock(ModelPicker, %{id: "mp-n_1", form: "mpf-n_1", node: @node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      h = html(ModelPicker, s)
      refute h =~ "<form"
      assert h =~ ~s(name="model" form="mpf-n_1") and h =~ ~s(name="thinking" form="mpf-n_1")
      assert h =~ ~r/type="submit" form="mpf-n_1"/
      shell = render_component(&ModelPicker.form_shell/1, id: "mpf-n_1", target: "#mp-n_1")
      assert shell =~ ~s(id="mpf-n_1") and shell =~ ~s(phx-submit="apply") and shell =~ ~s(phx-target="#mp-n_1")
      # same model, other thinking level: a thinking switch only; a bare row model confirms the provider ref
      {:noreply, s} =
        ModelPicker.handle_event("apply", %{"model" => "anthropic/claude-opus-4", "thinking" => "high"}, s)

      assert_received {:set_model, "n_1", nil, "high"}
      {:ok, s} = ModelPicker.update(%{node: %{@node | thinking: "high"}}, s)
      assert s.assigns.state == :applied
    end

    test "after a switch elsewhere, picking the list-load model again is a real switch (deepseek -> Opus back)" do
      s = sock(ModelPicker, %{id: "mp", node: @node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      # the session now runs gpt-5 high (switched here or elsewhere); the list was loaded while it ran opus
      {:ok, s} = ModelPicker.update(%{node: %{@node | model: "openai/gpt-5", thinking: "high"}}, s)
      assert s.assigns.cur == "openai/gpt-5"

      {:noreply, s} =
        ModelPicker.handle_event("apply", %{"model" => "anthropic/claude-opus-4", "thinking" => "medium"}, s)

      assert_received {:set_model, "n_1", "anthropic/claude-opus-4", "medium"}
      assert s.assigns.state == :pending
    end

    test "a host answer with another model or a refusal shows an error, never a silent no-op" do
      s = sock(ModelPicker, %{id: "mp", node: @node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      {:noreply, s} = ModelPicker.handle_event("apply", %{"model" => "openai/gpt-5", "thinking" => "low"}, s)
      f = ModelPicker.switched(s, {:ok, %{"model" => "anthropic/claude-opus-4", "level" => "medium"}})
      assert f.assigns.state == :failed and f.assigns.state_msg =~ "still runs claude-opus-4 · medium"
      assert html(ModelPicker, f) =~ "failed: the session still runs claude-opus-4"
      f = ModelPicker.switched(s, {:ok, %{"model" => "openai/gpt-5", "level" => "medium", "clamped" => true}})
      assert f.assigns.state == :failed and f.assigns.state_msg =~ "thinking medium, not low"
      f = ModelPicker.switched(s, {:error, "unknown model gpt-5"})
      assert f.assigns.state == :failed and f.assigns.state_msg == "unknown model gpt-5"
      ok = ModelPicker.switched(s, {:ok, %{"model" => "openai/gpt-5", "level" => "low"}})
      assert ok.assigns.state == :pending
    end

    defmodule CachedFake do
      def models_cached(_), do: {:ok, %{models: [%{provider: "openai", id: "gpt-5", name: "GPT-5"}], error: nil}}

      def models(_),
        do:
          (
            Process.sleep(1_500)

            {:ok,
             %{
               models: [
                 %{provider: "openai", id: "gpt-5", name: "GPT-5"},
                 %{provider: "anthropic", id: "claude-opus-4", name: "Opus 4"}
               ]
             }}
          )

      def set_model(_, _, _), do: {:ok, "c1"}
    end

    test "open never waits for the live catalog: the cached list shows at once, the live one replaces it" do
      s = sock(ModelPicker, %{id: "mp", node: @node, read: CachedFake, actions: CachedFake})
      s = %{s | transport_pid: self()}
      {us, {:noreply, s}} = :timer.tc(fn -> ModelPicker.handle_event("open", %{}, s) end)
      # the live call sleeps 1.5 s: any wait for it exceeds this budget; open itself took 650 ms under 8-BEAM load
      assert us < 1_000_000, "open blocked #{div(us, 1000)} ms"
      assert s.assigns.loaded and s.assigns.loading
      assert html(ModelPicker, s) =~ "GPT-5"
      # the live answer arrives: the list is replaced, a pick already made is kept
      s = %{s | assigns: Map.put(s.assigns, :sel_model, "openai/gpt-5")}
      {:noreply, s} = ModelPicker.handle_async(:load, {:ok, CachedFake.models("n_1")}, s)
      assert length(s.assigns.models) == 2 and s.assigns.sel_model == "openai/gpt-5" and not s.assigns.loading
      # a failed refetch keeps the shown list
      {:noreply, f} = ModelPicker.handle_async(:load, {:ok, {:error, "timeout"}}, s)
      assert f.assigns.loaded and length(f.assigns.models) == 2 and f.assigns.error == "timeout"
    end

    test "the chip shows the picked model and thinking at once while the switch is pending" do
      s = sock(ModelPicker, %{id: "mp", node: @node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      {:noreply, s} = ModelPicker.handle_event("apply", %{"model" => "openai/gpt-5", "thinking" => "high"}, s)
      assert html(ModelPicker, s) =~ "gpt-5 · high ▾"
      # a refusal turns the chip back to what the session runs
      f = ModelPicker.switched(s, {:error, "unknown model gpt-5"})
      assert html(ModelPicker, f) =~ "claude-opus-4 · medium ▾"
    end

    test "groups the list by provider with readable names, cost tiers and the current model marked" do
      s = sock(ModelPicker, %{id: "mp", node: @node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      h = html(ModelPicker, s)
      assert h =~ ~s(<optgroup label="Anthropic">) and h =~ ~s(<optgroup label="OpenAI">)
      assert h =~ ~r/Opus 4 · top · current/
      assert ModelPicker.pretty("claude-opus-5-5") == "Claude Opus 5.5"
      assert ModelPicker.pretty("gpt-6.1-sol") == "GPT-6.1 Sol"
      assert ModelPicker.pretty("deepseek-v4-flash") == "DeepSeek V4 Flash"
      assert ModelPicker.label(%{"id" => "claude-opus-5-5", "name" => "claude-opus-5-5"}) == "Claude Opus 5.5"
      assert ModelPicker.label(%{"id" => "gpt-6-luna", "name" => "GPT-6 Luna"}) == "GPT-6 Luna"
    end

    test "offline read shows the error, never crashes" do
      s = sock(ModelPicker, %{id: "mp", node: %{@node | id: "n_off"}, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      assert html(ModelPicker, s) =~ "Topic offline"
    end
  end

  describe "CompleteDialog" do
    test "working session with kids: when + children fields, submit calls complete" do
      kids = [%{name: "k1"}, %{name: "k2"}]
      a = %{id: "cmpl", node: %{@node | status: "working"}, live_kids: kids, outcome: "found it", actions: Fake}
      h = render_component(CompleteDialog, a)
      assert h =~ "✔ Mark worker-a complete?"
      assert h =~ "After this turn"
      assert h =~ "Also complete 2 child sessions"
      assert h =~ "k1, k2"
      assert h =~ ~s(value="found it")

      s = sock(CompleteDialog, a)

      {:noreply, s} =
        CompleteDialog.handle_event(
          "submit",
          %{"outcome" => " done ", "when" => "now", "children" => ["keep", "complete"]},
          s
        )

      assert_received {:complete, "n_1", opts}
      assert opts[:outcome] == "done" and opts[:when] == :now and opts[:children] == :complete
      assert is_binary(opts[:idem_key])
      assert s.assigns.done
    end

    test "idle session: no when/kids, error shown" do
      a = %{id: "cmpl", node: %{@node | id: "n_bad"}, actions: Fake}
      h = render_component(CompleteDialog, a)
      refute h =~ "After this turn"
      refute h =~ "child session"
      s = sock(CompleteDialog, a)
      {:noreply, s} = CompleteDialog.handle_event("submit", %{"outcome" => ""}, s)
      assert html(CompleteDialog, s) =~ "topic offline"
    end
  end

  describe "AdoptCard" do
    @sg %{
      id: "p_1",
      topic: "t_1",
      kind: "build_suggestion",
      state: "open",
      node: "n_1",
      node_name: "worker-a",
      created_at: "2h ago",
      body: %{
        "title" => "Add cache",
        "what" => "a cache",
        "why" => "speed",
        "evidence" => ["r_9", "L-3", %{"ref" => "x"}],
        "path" => "lib/a.ex",
        "base_commit" => "0123456789ab",
        "patch" => "+x"
      }
    }
    test "renders and adopts once" do
      h = render_component(AdoptCard, id: "sg-p_1", sg: @sg, actions: Fake)
      assert h =~ "Add cache" and h =~ ~s(href="/r/r_9") and h =~ ~s(href="/ledger/L-3") and h =~ "<code>x</code>"
      assert h =~ "01234567" and h =~ "Adopt"
      s = sock(AdoptCard, %{id: "sg-p_1", sg: @sg, actions: Fake, notify: self()})
      {:noreply, s} = AdoptCard.handle_event("adopt", %{}, s)
      {:noreply, s} = AdoptCard.handle_event("adopt", %{}, s)
      assert_received {:adopt, "p_1", [topic: "t_1"]}
      assert_received {:control_done, :adopt, "p_1"}
      refute_received {:adopt, _, _}
      assert html(AdoptCard, s) =~ "adopted (sent)"
    end

    test "reject and defer resolve the proposal" do
      assert render_component(AdoptCard, id: "sg-p_1", sg: @sg, actions: Fake) =~ "Reject</button>"

      for {op, label} <- [{"reject", "rejected (sent)"}, {"defer", "deferred (sent)"}] do
        s = sock(AdoptCard, %{id: "sg-p_1", sg: @sg, actions: Fake, topic: "t_2"})
        {:noreply, s} = AdoptCard.handle_event(op, %{}, s)
        a = String.to_atom(op)
        assert_received {^a, "p_1", [topic: "t_2"]}
        assert html(AdoptCard, s) =~ label
      end
    end

    test "resolved suggestion has no buttons" do
      refute render_component(AdoptCard, id: "x", sg: %{@sg | state: "resolved"}) =~ "Adopt</button>"
    end
  end

  describe "SessionMenu" do
    test "items follow status" do
      w = render_component(SessionMenu, id: "sm", node: %{@node | status: "working"}, actions: Fake)
      assert w =~ "■ Stop" and w =~ "✕ Kill" and w =~ "Mark complete" and not (w =~ "Reopen")
      c = render_component(SessionMenu, id: "sm", node: %{@node | status: "complete"} |> Map.put(:outcome, "shipped"))
      assert c =~ "↺ Reopen" and c =~ "shipped" and not (c =~ "Kill")
      d = render_component(SessionMenu, id: "sm", node: %{@node | status: "stopped"})
      assert d =~ "▶ Resume"
      r = render_component(SessionMenu, id: "sm", node: Map.put(@node, :is_root, true))
      refute r =~ "Kill"
      refute r =~ "Mark complete"
      refute r =~ "Archive"
      assert c =~ "🗄 Archive" and not (w =~ "Archive")

      a =
        render_component(SessionMenu,
          id: "sm",
          node: Map.merge(@node, %{status: "complete", archived_at: "2026-01-01"})
        )

      assert a =~ "Unarchive"
    end

    test "Rename session leads the menu and Mark complete is the first state item" do
      h = render_component(SessionMenu, id: "sm", node: %{@node | status: "idle"})
      [_, list] = String.split(h, ~s(class="smenu-list">), parts: 2)
      assert list =~ ~r/^\s*<button data-mi="srename" id="sm-srename"/
      assert Enum.take(mi(h), 2) == ["srename", "complete"]
    end

    test "ops call Actions and close; complete opens the dialog" do
      for {st, op} <- [
            {"working", "abort"},
            {"stopped", "resume"},
            {"idle", "kill"},
            {"complete", "reopen"},
            {"complete", "archive"}
          ] do
        s = sock(SessionMenu, %{id: "sm", node: %{@node | status: st}, actions: Fake, notify: self()})
        {:noreply, s} = SessionMenu.handle_event("op", %{"op" => op}, s)
        a = String.to_atom(op)
        assert_received {^a, "n_1"}
        assert_received {:control_done, ^a, "n_1"}
        refute s.assigns.show
      end

      s = sock(SessionMenu, %{id: "sm", node: @node, actions: Fake})
      {:noreply, s} = SessionMenu.handle_event("complete", %{}, s)
      assert s.assigns.completing
    end
  end

  describe "SessionMenu topic and session items" do
    @root Map.merge(@node, %{is_root: true, topic: "t_1", topic_name: "Topic One"})
    @gone [
      "Pause",
      "Resume all",
      "Clear queue",
      "Handoff",
      "Copy id",
      "Archive all completed",
      "Open chat",
      "Open report"
    ]

    defp mi(h), do: Enum.map(Regex.scan(~r/data-mi="([a-z_]+)"/, h), &List.last/1)

    defp drain do
      receive do
        {:control_done, _, _} -> drain()
      after
        0 -> :ok
      end
    end

    test "the topic menu has exactly the seven topic items, in order, and none of the removed ones" do
      for st <- ~w(working idle) do
        r = render_component(SessionMenu, id: "sm", node: %{@root | status: st}, actions: Fake)
        assert mi(r) == ~w(rename settings model where relaunch tops archive_topic)

        assert r =~ "✎ Rename topic" and r =~ "⚙ Topic settings" and r =~ "◇ Model" and r =~ "✎ Where to" and
                 r =~ "⟳ Restart manager" and r =~ "⇉ Merge, move or undo…" and r =~ "🗄 Archive topic…"

        assert r =~ ~s(id="smenu-topic-settings" href="/t/t_1/settings") and r =~ ">Topic</h3>" and
                 r =~ ">Move and undo</h3>"

        for g <- @gone ++ ["Mark complete", "■ Stop", "Send now"], do: refute(r =~ g, g)
      end
    end

    test "a session's menu shows at most eight items, only the ones its state allows" do
      for {extra, want} <- [
            {%{status: "working"}, ~w(complete stop send_now kill)},
            {%{status: "working", topic_online: false}, ~w(complete send_now kill)},
            {%{status: "idle"}, ~w(complete archive kill)},
            {%{status: "paused"}, ~w(complete resume archive kill)},
            {%{status: "stopped"}, ~w(complete resume archive)},
            {%{status: "complete"}, ~w(reopen archive)},
            {%{status: "complete", archived_at: "2026-01-01"}, ~w(reopen unarchive delete)}
          ] do
        h = render_component(SessionMenu, id: "sm", node: Map.merge(@node, extra), actions: Fake)
        # Rename session sits outside the eight state items, so it leads every session menu
        assert mi(h) == ["srename" | want], inspect(extra)
        assert length(want) <= 8
        for g <- @gone ++ ["Rename topic", "Where to"], do: refute(h =~ g, g)
      end
    end

    test "send now, restart manager and archive topic call Actions; a removed op errors without a crash" do
      n = Map.merge(@node, %{status: "working", topic: "t_1"})
      s = sock(SessionMenu, %{id: "sm", node: n, actions: Fake, notify: self()})
      {:noreply, s} = SessionMenu.handle_event("op", %{"op" => "send_now"}, s)
      assert_received {:send_now, "n_1"}
      refute s.assigns.show

      for {op, msg} <- [{"relaunch", {:relaunch_root, "t_1"}}, {"archive_topic", {:archive_topic, "t_1"}}] do
        s = sock(SessionMenu, %{id: "sm", node: @root, actions: Fake, notify: self()})
        {:noreply, _} = SessionMenu.handle_event("op", %{"op" => op}, s)
        assert_received ^msg
      end

      drain()

      for op <- ~w(pause clear_queue handoff pause_all resume_all archive_completed) do
        s = sock(SessionMenu, %{id: "sm", node: n, actions: Fake, notify: self()})
        {:noreply, s} = SessionMenu.handle_event("op", %{"op" => op}, s)
        assert s.assigns.show and s.assigns.error =~ "no longer"
        refute_received {:control_done, _, _}
      end
    end

    test "rename topic saves through Actions" do
      s = sock(SessionMenu, %{id: "sm", node: @root, actions: Fake, notify: self()})
      {:noreply, s} = SessionMenu.handle_event("rename", %{}, s)
      assert s.assigns.renaming and html(SessionMenu, s) =~ "rename_save"
      {:noreply, s2} = SessionMenu.handle_event("rename_save", %{"name" => ""}, s)
      assert s2.assigns.error =~ "empty"
      {:noreply, _} = SessionMenu.handle_event("rename_save", %{"name" => "new-name"}, s)
      assert_received {:rename_topic, "t_1", "new-name"}
      assert_received {:control_done, :rename_topic, "t_1"}
    end
  end

  @pick_node %{id: "n_1", name: "worker-a", model: "claude-opus-4", thinking: "medium", status: "idle"}

  defp picked(node, pick) do
    s = sock(ModelPicker, %{id: "mpp", node: node, read: Fake, actions: Fake})
    {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
    {:noreply, s} = ModelPicker.handle_event("apply", pick, s)
    s
  end

  describe "ModelPicker switch truth" do
    test "a minimal pick jcode runs as low is not a failure and the chip takes low" do
      s = picked(@pick_node, %{"model" => "anthropic/claude-opus-4", "thinking" => "minimal"})
      assert s.assigns.state == :pending

      s = ModelPicker.switched(s, {:ok, %{"model" => "anthropic/claude-opus-4", "level" => "low"}})
      assert s.assigns.state == :pending
      assert s.assigns.sel_thinking == "low"
    end

    test "a minimal pick is applied once the row runs low" do
      s = picked(%{@pick_node | thinking: "low"}, %{"model" => "anthropic/claude-opus-4", "thinking" => "minimal"})
      s = ModelPicker.switched(s, {:ok, %{"model" => "anthropic/claude-opus-4", "level" => "low"}})
      assert s.assigns.state == :applied
    end

    test "a busy session's switch stays queued until jcode answers" do
      s = picked(@pick_node, %{"model" => "openai/gpt-5", "thinking" => "high"})
      s = ModelPicker.switched(s, {:ok, %{"model" => "openai/gpt-5", "level" => "high", "queued" => true}})
      assert s.assigns.state == :queued
    end

    test "a queued pick the row never runs clears its marker and says what jcode runs" do
      # the bug: a thinking pick on a busy session logged the old model (haiku); jcode ran sonnet from its next request
      s =
        picked(%{@pick_node | model: "claude-haiku-4", thinking: "xhigh"}, %{
          "model" => "claude-haiku-4",
          "thinking" => "xhigh"
        })

      s = ModelPicker.switched(s, {:ok, %{"model" => "claude-haiku-4", "level" => "xhigh", "queued" => true}})
      assert s.assigns.state == :queued
      {:ok, s} = ModelPicker.update(%{node: %{@pick_node | model: "claude-sonnet-5-5", thinking: "xhigh"}}, s)
      h = html(ModelPicker, s)
      assert s.assigns.state == :failed
      assert h =~ "claude-sonnet-5-5 · xhigh ▾"
      assert h =~ "Now: <b>claude-sonnet-5-5"
      assert h =~ "the session runs claude-sonnet-5-5 · xhigh, not claude-haiku-4 · xhigh"
      refute h =~ "pending: applies after the running tool returns"
    end

    test "a pick the row marks as parked shows the busy label until the row drops the mark" do
      s = sock(ModelPicker, %{id: "mp", node: Map.put(@node, :pick_queued, true), read: Fake, actions: Fake})
      assert html(ModelPicker, s) =~ "pending: applies after the running tool returns"

      # jcode ran the pick at its request: the row drops the mark and shows what it runs
      {:ok, s} = ModelPicker.update(%{node: @node}, s)
      refute html(ModelPicker, s) =~ "pending: applies"
      assert html(ModelPicker, s) =~ "claude-opus-4"
    end

    test "a queued pick ends when the row drops its mark without running it, and the chip shows the row" do
      s =
        picked(%{@pick_node | model: "claude-haiku-4", thinking: "xhigh"}, %{
          "model" => "claude-sonnet-5-5",
          "thinking" => "xhigh"
        })

      s = ModelPicker.switched(s, {:ok, %{"model" => "claude-sonnet-5-5", "level" => "xhigh", "queued" => true}})
      assert s.assigns.state == :queued

      {:ok, s} =
        ModelPicker.update(
          %{node: Map.put(%{@pick_node | model: "claude-haiku-4", thinking: "xhigh"}, :pick_queued, true)},
          s
        )

      assert html(ModelPicker, s) =~ "pending: applies after the running tool returns"

      # the turn ended and jcode did not run the pick: the row keeps its model and drops the mark
      {:ok, s} = ModelPicker.update(%{node: %{@pick_node | model: "claude-haiku-4", thinking: "xhigh"}}, s)
      assert s.assigns.state == nil
      h = html(ModelPicker, s)
      refute h =~ "pending: applies"
      assert h =~ "claude-haiku-4 · xhigh"
    end

    test "a queued pick shows in the chip at once while the Now line keeps what jcode runs" do
      s = picked(@pick_node, %{"model" => "openai/gpt-5", "thinking" => "high"})
      assert html(ModelPicker, s) =~ "gpt-5 · high ▾"
      s = ModelPicker.switched(s, {:ok, %{"model" => "openai/gpt-5", "level" => "high", "queued" => true}})
      h = html(ModelPicker, s)
      assert h =~ "gpt-5 · high ▾"
      assert h =~ "pending: applies after the running tool returns"
      assert h =~ "Now: <b>claude-opus-4"
    end

    test "a queued minimal pick clears when the row runs it as low" do
      s = picked(@pick_node, %{"model" => "anthropic/claude-opus-4", "thinking" => "minimal"})

      s =
        ModelPicker.switched(s, {:ok, %{"model" => "anthropic/claude-opus-4", "level" => "minimal", "queued" => true}})

      assert s.assigns.state == :queued
      {:ok, s} = ModelPicker.update(%{node: %{@pick_node | thinking: "low"}}, s)
      assert s.assigns.state == :applied
    end

    test "a queued pick shows as queued in the chip and the picker until jcode applies it" do
      s = picked(@pick_node, %{"model" => "openai/gpt-5", "thinking" => "high"})
      s = ModelPicker.switched(s, {:ok, %{"model" => "openai/gpt-5", "level" => "high", "queued" => true}})
      h = html(ModelPicker, s)
      assert length(Regex.scan(~r/pending: applies after the running tool returns/, h)) == 2
      {:ok, s} = ModelPicker.update(%{node: %{@pick_node | model: "openai/gpt-5", thinking: "high"}}, s)
      assert s.assigns.state == :applied
      refute html(ModelPicker, s) =~ "pending: applies after the running tool returns"
    end

    test "a real level mismatch still fails and says what the session runs" do
      s = picked(@pick_node, %{"model" => "anthropic/claude-opus-4", "thinking" => "high"})
      s = ModelPicker.switched(s, {:ok, %{"model" => "anthropic/claude-opus-4", "level" => "low"}})
      assert s.assigns.state == :failed
      assert s.assigns.state_msg =~ "runs thinking low, not high"
    end

    test "a model-only switch sends no level, so the session keeps its stored one" do
      picked(@pick_node, %{"model" => "openai/gpt-5", "thinking" => "medium"})
      assert_received {:set_model, "n_1", "openai/gpt-5", nil}
    end

    test "a level Lili changes on the same model is sent as the pick" do
      picked(@pick_node, %{"model" => "anthropic/claude-opus-4", "thinking" => "high"})
      assert_received {:set_model, "n_1", nil, "high"}
    end

    test "reopening after the row moved shows the row's model and level, not the stale pick" do
      s = sock(ModelPicker, %{id: "mpp", node: @pick_node, read: Fake, actions: Fake})
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      {:ok, s} = ModelPicker.update(%{node: %{@pick_node | model: "gpt-5", thinking: "low"}}, s)
      {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
      assert s.assigns.sel_model =~ "gpt-5"
      assert s.assigns.sel_thinking == "low"

      {:noreply, _} = ModelPicker.handle_event("apply", %{"thinking" => "low"}, s)
      assert_received {:set_model, "n_1", nil, "low"}
      refute_received {:set_model, "n_1", "anthropic/claude-opus-4", _}
    end
  end

  describe "AccessEditor" do
    @ask %{id: "a_1", irreversible_class: "access", fields: ~s({"access":{"write":["src/**"],"network":"hub-only"}})}

    test "edit an access ask: prefilled, sends option edit with the access" do
      s = sock(AccessEditor, %{id: "acc", ask: @ask, actions: Fake, notify: self()})
      {:noreply, s} = AccessEditor.handle_event("toggle", %{}, s)
      h = html(AccessEditor, s)
      assert h =~ "src/**" and h =~ "Allow edited"
      {:noreply, s} = AccessEditor.handle_event("save", %{"write" => "src/**\ndocs/", "network" => "off"}, s)

      assert_received {:answer_ask, "a_1",
                       %{"option" => "edit", "access" => %{"write" => ["src/**", "docs/"], "network" => "off"}}}

      assert s.assigns.done
    end

    test "session access: a widening asks to confirm first" do
      s = sock(AccessEditor, %{id: "acc", node: %{id: "n_1", access: %{"write" => []}}, actions: Fake, notify: self()})
      {:noreply, s} = AccessEditor.handle_event("save", %{"commit" => "true"}, s)

      assert s.assigns.confirm =~ "commits" and
               html(AccessEditor, Map.update!(s, :assigns, &Map.put(&1, :open, true))) =~ "Confirm wider access"

      {:noreply, s} = AccessEditor.handle_event("save", %{"commit" => "true", "confirm_widen" => "true"}, s)
      assert_received {:set_access, "n_1", %{"commit" => true}, [confirm_widen: true]}
      assert_received {:control_done, :set_access, "n_1"}
      assert s.assigns.done
    end
  end
end
