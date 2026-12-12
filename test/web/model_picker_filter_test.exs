defmodule PoliankaWeb.ModelPickerFilterTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.ModelPicker

  defmodule Big do
    @moduledoc false
    defp tell(msg), do: send(List.last(Process.get(:"$callers")), msg)

    def models(_nid) do
      router =
        for i <- 1..437, do: %{provider: "openrouter", id: "vendor#{i}/model-#{i}", name: "vendor#{i}/model-#{i}"}

      direct =
        for i <- 1..83,
            do: %{provider: if(rem(i, 2) == 0, do: "openai", else: "anthropic"), id: "m-#{i}", name: "M #{i}"}

      cur = [
        %{provider: "anthropic", id: "claude-opus-4", name: "Opus 4"},
        %{provider: "openrouter", id: "qwen/qwen4-max", name: "qwen/qwen4-max"}
      ]

      {:ok, %{models: cur ++ direct ++ router, default: "openai/m-2", default_thinking: "high"}}
    end

    def set_model(nid, m, t) do
      tell({:set_model, nid, m, t})
      {:ok, "c1"}
    end
  end

  @node %{id: "n_1", name: "worker-a", model: "claude-opus-4", thinking: "medium", status: "idle"}

  defp opened do
    {:ok, s} = ModelPicker.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = ModelPicker.update(%{id: "mp", node: @node, read: Big, actions: Big}, s)
    {:noreply, s} = ModelPicker.handle_event("open", %{}, s)
    s
  end

  defp html(s),
    do:
      render_component(ModelPicker, Map.drop(s.assigns, [:__changed__, :myself, :flash]) |> Map.put(:id, s.assigns.id))

  test "522 models render as one searchable list: current first, one group per provider, every row filterable" do
    h = html(opened())
    assert length(Regex.scan(~r/role="listbox"/, h)) == 1
    assert length(Regex.scan(~r/class="mp-search"/, h)) == 1
    refute h =~ "<select name=\"model\""
    rows = Regex.scan(~r/<div class="mp-opt[^"]*"[^>]*>/, h) |> Enum.map(&hd/1)
    # 522 listed plus the current model shown again on top
    assert length(rows) == 523
    assert Enum.all?(rows, &(&1 =~ "data-ref=" and &1 =~ "data-q="))
    [first | _] = rows
    assert first =~ ~s(data-ref="anthropic/claude-opus-4")
    assert h =~ ~s(<div class="mp-gh">OpenRouter</div>)
    assert h =~ ~r/data-q="[^"]*qwen\/qwen4-max[^"]*openrouter/
    assert h =~ ~r/<input[^>]*type="hidden"[^>]*name="model"|<input[^>]*name="model"[^>]*type="hidden"/
    {a, _} = :binary.match(h, ~s(class="mp-gh">Anthropic))
    {o, _} = :binary.match(h, ~s(class="mp-gh">OpenRouter))
    assert a < o
  end

  test "picking an OpenRouter model and an effort applies both through set_model" do
    s = opened()

    {:noreply, _} =
      ModelPicker.handle_event("apply", %{"model" => "openrouter/qwen/qwen4-max", "thinking" => "high"}, s)

    assert_received {:set_model, "n_1", "openrouter/qwen/qwen4-max", "high"}
  end

  test "query text covers label, id and provider, lowercased" do
    q = ModelPicker.query_text(%{provider: "openrouter", id: "Qwen/Qwen4-Max", name: "Qwen 4 Max"})
    assert q =~ "qwen 4 max" and q =~ "qwen/qwen4-max" and q =~ "openrouter"
  end
end
