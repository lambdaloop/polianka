defmodule PoliankaWeb.ControlsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.{ModelPicker, CompleteDialog, AdoptCard, SessionMenu}

  defmodule Fake do
    # Calls run inside a Task (2 s cap); report to the test process via $callers.
    defp tell(msg), do: send(List.last(Process.get(:"$callers")), msg)
    def models("n_off"), do: {:error, "Topic offline: model switching needs the topic online."}
    def models(nid) do
      tell({:models, nid})
      {:ok, %{models: [%{provider: "anthropic", id: "claude-opus-4", name: "Opus 4", tier: "top"},
                       %{"provider" => "openai", "id" => "gpt-5", "name" => "GPT-5", "reasoning" => false}],
              default: "openai/gpt-5", default_thinking: "high"}}
    end
    def set_model(nid, m, t), do: (tell({:set_model, nid, m, t}); {:ok, "c1"})
    def complete("n_bad", _), do: {:error, "topic offline"}
    def complete(nid, opts), do: (tell({:complete, nid, opts}); {:ok, "c2"})
    def adopt(id, opts), do: (tell({:adopt, id, opts}); {:ok, "c3"})
    def reject_proposal(id, opts), do: (tell({:reject, id, opts}); {:ok, "c4"})
    def defer_proposal(id, opts), do: (tell({:defer, id, opts}); {:ok, "c5"})
    for op <- [:abort, :resume, :kill, :reopen, :archive, :unarchive], do: (def unquote(op)(nid), do: (tell({unquote(op), nid}); {:ok, "c"}))
  end

  defp sock(mod, assigns) do
    {:ok, s} = mod.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = mod.update(assigns, s)
    s
  end

  defp html(mod, s), do: render_component(mod, Map.drop(s.assigns, [:__changed__, :myself, :flash]) |> Map.put(:id, s.assigns.id))

  @node %{id: "n_1", name: "worker-a", model: "claude-opus-4", thinking: "medium", status: "idle"}

  describe "ModelPicker" do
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
      assert h =~ ~r/<option[^>]*selected[^>]*value="anthropic\/claude-opus-4"|value="anthropic\/claude-opus-4"[^>]*selected/

      {:noreply, s} = ModelPicker.handle_event("apply", %{"model" => "openai/gpt-5", "thinking" => "low"}, s)
      assert_received {:set_model, "n_1", "openai/gpt-5", "low"}
      assert s.assigns.state == :pending
      assert html(ModelPicker, s) =~ "switching to gpt-5 · low"
      # the session row reporting the new model confirms it
      {:ok, s} = ModelPicker.update(%{node: %{@node | model: "openai/gpt-5", thinking: "low"}}, s)
      assert s.assigns.state == :applied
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
      {:noreply, s} = CompleteDialog.handle_event("submit", %{"outcome" => " done ", "when" => "now", "children" => ["keep", "complete"]}, s)
      assert_received {:complete, "n_1", opts}
      assert opts[:outcome] == "done" and opts[:when] == :now and opts[:children] == :complete
      assert is_binary(opts[:idem])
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
    @sg %{id: "p_1", topic: "t_1", kind: "build_suggestion", state: "open", node: "n_1", node_name: "worker-a", created_at: "2h ago",
          body: %{"title" => "Add cache", "what" => "a cache", "why" => "speed", "evidence" => ["r_9", "L-3", %{"ref" => "x"}],
                  "path" => "lib/a.ex", "base_commit" => "0123456789ab", "patch" => "+x"}}
    test "renders and adopts once" do
      h = render_component(AdoptCard, id: "sg-p_1", sg: @sg, actions: Fake)
      assert h =~ "Add cache" and h =~ ~s(href="/r/r_9") and h =~ ~s(href="/ledger/L-3") and h =~ "<code>x</code>"
      assert h =~ "01234567" and h =~ "Adopt"
      s = sock(AdoptCard, %{id: "sg-p_1", sg: @sg, actions: Fake})
      {:noreply, s} = AdoptCard.handle_event("adopt", %{}, s)
      {:noreply, s} = AdoptCard.handle_event("adopt", %{}, s)
      assert_received {:adopt, "p_1", [topic: "t_1"]}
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
      a = render_component(SessionMenu, id: "sm", node: Map.merge(@node, %{status: "complete", archived_at: "2026-01-01"}))
      assert a =~ "Unarchive"
    end

    test "ops call Actions and close; complete opens the dialog" do
      for {st, op} <- [{"working", "abort"}, {"stopped", "resume"}, {"idle", "kill"}, {"complete", "reopen"}, {"complete", "archive"}] do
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
end
