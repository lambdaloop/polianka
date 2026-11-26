defmodule PoliankaWeb.AckTest do
  # Transient acks (flash_msg, :info flash, adopt "sent", access "sent", model "✓", menu note) clear by themselves.
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.{AdoptCard, AccessEditor, ModelPicker}

  @endpoint PoliankaWeb.Endpoint

  defmodule Fake do
    def models(_),
      do:
        {:ok,
         %{
           models: [%{"provider" => "openai", "id" => "gpt-5", "name" => "GPT-5"}],
           default: "openai/gpt-5",
           default_thinking: "high"
         }}

    def set_model(_, _, _), do: {:ok, "c1"}
    def adopt(_, _), do: {:ok, "c3"}
    def set_access(_, _, _), do: {:ok, "c"}
  end

  defmodule Host do
    use Phoenix.LiveView
    on_mount PoliankaWeb.Ack

    def mount(_p, _s, socket),
      do:
        {:ok,
         assign(socket,
           flash_msg: nil,
           node: %{id: "n_1", name: "w", model: "anthropic/claude-opus-4", thinking: "medium", status: "idle"}
         )}

    def handle_event("say", _p, socket),
      do: {:noreply, socket |> assign(flash_msg: "Kept.") |> put_flash(:info, "grant sent")}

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
    Application.put_env(
      :polianka,
      PoliankaWeb.Endpoint,
      Keyword.merge(Application.get_env(:polianka, PoliankaWeb.Endpoint, []),
        secret_key_base: String.duplicate("k", 64),
        server: false
      )
    )

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    unless Process.whereis(PoliankaWeb.Endpoint), do: start_supervised!(PoliankaWeb.Endpoint)
    :ok
  end

  setup do
    on_exit(fn -> Polianka.Config.delete_test(:ack_clear_ms) end)
  end

  defp drive(v) do
    render_click(element(v, "#say"))
    render_click(element(v, "#ad button[phx-click=adopt]"))
    render_click(element(v, "#ae button[phx-click=toggle]"))
    render_submit(element(v, "#ae form"), %{"read" => "**"})
    render_click(element(v, "#mp"))
    render_submit(element(v, "#mp form[data-mp]"), %{"model" => "openai/gpt-5", "thinking" => "high"})
  end

  defp host_applies(v) do
    send(v.pid, {:node, %{id: "n_1", name: "w", model: "openai/gpt-5", thinking: "high", status: "idle"}})
  end

  test "flashes and pending/sent/applied acks show while the window is open" do
    # a long window: no timer can fire while the test asserts, so there is no timing race
    Polianka.Config.put_test(:ack_clear_ms, 60_000)
    {:ok, v, _} = live_isolated(Phoenix.ConnTest.build_conn(), Host)
    drive(v)

    h = render(v)
    assert h =~ "Kept."
    assert h =~ "grant sent"
    assert h =~ "adopted (sent)"
    assert has_element?(v, "#ae", "sent")
    assert has_element?(v, "#mstate-n_1", "◌")

    # the host now reports the model we asked for: pending resolves to applied
    host_applies(v)
    assert has_element?(v, "#mstate-n_1", "✓")
  end

  test "transient acks clear on their own timers" do
    # a short window: the end state is asserted only after a deadline, so the outcome does not depend on timing
    Polianka.Config.put_test(:ack_clear_ms, 20)
    {:ok, v, _} = live_isolated(Phoenix.ConnTest.build_conn(), Host)
    drive(v)
    host_applies(v)

    assert eventually(fn ->
             h = render(v)

             not Enum.any?(["Kept.", "grant sent", "adopted (sent)"], &(h =~ &1)) and
               not has_element?(v, "#ae", "sent") and
               not has_element?(v, "#mstate-n_1", "✓")
           end)
  end

  defp eventually(fun, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      fun.() -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> Process.sleep(10) && eventually(fun, deadline)
    end
  end
end
