defmodule Polianka.Tools.Hub.ViewCookieTopicTest do
  # A topic node has no endpoint secret: `hub_view_cookie` asks core over the topic link (`TopicNode.Link.ask`).
  # Global app env (:roles) and the registered link name: not async.
  use ExUnit.Case, async: false
  alias Polianka.Tools.Hub

  defmodule FakeLink do
    @moduledoc false
    # stands in for Polianka.TopicNode.Link: it reports each question to the test and answers with `reply`
    use GenServer

    def start_link({pid, reply}),
      do: GenServer.start_link(__MODULE__, {pid, reply}, name: Polianka.TopicNode.Link)

    @impl true
    def init(st), do: {:ok, st}

    @impl true
    def handle_call({:ask, q, args, _timeout}, _from, {pid, reply} = st) do
      send(pid, {:asked, q, args})
      {:reply, reply, st}
    end
  end

  setup do
    Application.put_env(:polianka, :roles, ["topic"])
    on_exit(fn -> Application.delete_env(:polianka, :roles) end)
    :ok
  end

  defp ctx, do: %{session: "n1", topic: "t1", key: "k1", ts: "2026-11-23T00:00:00Z", proj: nil}

  defp cookie(exp),
    do: %{
      "cookie" => "COOKIE-FROM-CORE",
      "name" => "_polianka_elixir",
      "exp" => exp,
      "expires_at" => "2026-12-08T01:00:00Z",
      "base_url" => "http://127.0.0.1:8442"
    }

  test "a topic node gets the cookie from core over the link and mints nothing itself" do
    exp = System.os_time(:second) + 3600
    start_supervised!({FakeLink, {self(), {:ok, cookie(exp)}}})

    assert {:ok, [ev], %{"text" => text, "details" => c}} =
             Hub.build("hub_view_cookie", %{"minutes" => 500}, ctx())

    # core got the viewer and the clamped minutes; the cookie is the one core returned
    assert_received {:asked, "view_cookie", %{"viewer" => "n1", "minutes" => 60}}
    assert c["cookie"] == "COOKIE-FROM-CORE"
    assert text =~ "export PE_COOKIE='COOKIE-FROM-CORE'"
    assert ev["type"] == "view_cookie.issued"
    refute inspect(ev) =~ "COOKIE-FROM-CORE"
  end

  test "with the topic link down the cookie fails at once with a clear message, well inside 30 s" do
    t0 = System.monotonic_time(:millisecond)

    assert {:error, msg} = Hub.build("hub_view_cookie", %{}, ctx())
    assert msg =~ "hub_view_cookie: core cannot be reached: the topic link is down"
    assert System.monotonic_time(:millisecond) - t0 < 30_000
  end

  test "core's refusal is reported as an error, not a cookie" do
    start_supervised!({FakeLink, {self(), {:error, "no such viewer"}}})

    assert {:error, "hub_view_cookie: core refused: no such viewer"} = Hub.build("hub_view_cookie", %{}, ctx())
  end

  test "a core reply without a cookie is an error" do
    start_supervised!({FakeLink, {self(), {:ok, %{"name" => "_polianka_elixir"}}}})

    assert {:error, "hub_view_cookie: core answered without a cookie"} = Hub.build("hub_view_cookie", %{}, ctx())
  end
end
