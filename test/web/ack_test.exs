defmodule PoliankaWeb.AckTest do
  # Transient acks (flash_msg, :info flash, adopt "sent", access "sent", model "✓ now …", menu note) clear by themselves.
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.{AdoptCard, AccessEditor, ModelPicker}

  @endpoint PoliankaWeb.Endpoint

  defmodule Fake do
    def models(_), do: {:ok, %{models: [%{"provider" => "openai", "id" => "gpt-5", "name" => "GPT-5"}], default: "openai/gpt-5", default_thinking: "high"}}
    def set_model(_, _, _), do: {:ok, "c1"}
    def adopt(_, _), do: {:ok, "c3"}
    def set_access(_, _, _), do: {:ok, "c"}
  end

  defmodule Host do
    use Phoenix.LiveView
    on_mount PoliankaWeb.Ack

    def mount(_p, _s, socket),
      do: {:ok, assign(socket, flash_msg: nil, node: %{id: "n_1", name: "w", model: "anthropic/claude-opus-4", thinking: "medium", status: "idle"})}

    def handle_event("say", _p, socket), do: {:noreply, socket |> assign(flash_msg: "Kept.") |> put_flash(:info, "grant sent")}
    def handle_info({:node, n}, socket), do: {:noreply, assign(socket, node: n)}
    def handle_info(_, socket), do: {:noreply, socket}

    def render(assigns) do
      ~H"""
      <p id="fm">{@flash_msg}</p>
      <p id="fi">{Phoenix.Flash.get(@flash, :info)}</p>
      <button id="say" phx-click="say">say</button>
      <.live_component module={AdoptCard} id="ad" sg={%{id: "s1", kind: "build_suggestion", state: "open", takeaway: "t"}} actions={PoliankaWeb.AckTest.Fake} />
      <.live_component module={AccessEditor} id="ae" node={@node} actions={PoliankaWeb.AckTest.Fake} />
      <.live_component module={ModelPicker} id="mp" node={@node} read={PoliankaWeb.AckTest.Fake} actions={PoliankaWeb.AckTest.Fake} />
      """
    end
  end

  setup_all do
    Application.put_env(:polianka, PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64), server: false))
    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    :ok
  end

  setup do
    Application.put_env(:polianka, :ack_clear_ms, 150)
    on_exit(fn -> Application.delete_env(:polianka, :ack_clear_ms) end)
  end

  test "flashes and pending/sent acks resolve or auto-dismiss" do
    {:ok, v, _} = live_isolated(Phoenix.ConnTest.build_conn(), Host)

    render_click(element(v, "#say"))
    render_click(element(v, "#ad button[phx-click=adopt]"))
    render_click(element(v, "#ae button[phx-click=toggle]"))
    render_submit(element(v, "#ae form"), %{"read" => "**"})
    render_click(element(v, "#mp"))
    render_submit(element(v, "#mp form[data-mp]"), %{"model" => "openai/gpt-5", "thinking" => "high"})
    h = render(v)
    assert h =~ "Kept." and h =~ "grant sent" and h =~ "adopted (sent)" and h =~ "switching to"
    assert has_element?(v, "#ae", "sent")

    # the host now reports the model we asked for: pending resolves to applied
    send(v.pid, {:node, %{id: "n_1", name: "w", model: "openai/gpt-5", thinking: "high", status: "idle"}})
    assert render(v) =~ "✓ now"

    Process.sleep(400)
    h = render(v)
    refute h =~ "Kept."
    refute h =~ "grant sent"
    refute h =~ "adopted (sent)"
    refute h =~ "✓ now"
    refute h =~ "switching to"
    refute has_element?(v, "#ae", "sent")
  end
end
