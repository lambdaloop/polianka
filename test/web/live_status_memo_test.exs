defmodule PoliankaWeb.LiveStatusMemoTest do
  use ExUnit.Case, async: true

  alias PoliankaWeb.SessionLive.Components

  # B109: one render asks for the working state twice (buttons and status line); a busy session server
  # must not be called synchronously for each of them.
  defmodule Stub do
    @behaviour :gen_statem
    def callback_mode, do: :handle_event_function

    def init({test, id}) do
      {:ok, _} = Registry.register(Polianka.Registry, {:session, id}, nil)
      {:ok, :idle, test}
    end

    def handle_event({:call, from}, :info, _state, test) do
      send(test, :info_asked)
      {:keep_state_and_data, [{:reply, from, %{status: :working}}]}
    end
  end

  test "B109: repeated reads within one render ask the session server once" do
    id = "s_memo_#{System.unique_integer([:positive])}"
    {:ok, _pid} = :gen_statem.start_link(Stub, {self(), id}, [])

    assert Components.live_status(id) == "working"
    assert Components.live_status(id) == "working"
    assert Components.working?(%{"id" => id, "status" => "idle"})

    assert_received :info_asked
    refute_received :info_asked
  end
end
