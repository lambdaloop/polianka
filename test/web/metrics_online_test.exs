defmodule PoliankaWeb.MetricsOnlineTest do
  # B145: /metrics asks the running topics in parallel, so slow topics do not add up
  use ExUnit.Case, async: false
  alias PoliankaWeb.MetricsController

  defmodule SlowTopic do
    use GenServer
    def start_link(id), do: GenServer.start_link(__MODULE__, id)

    @impl true
    def init(id) do
      {:ok, _} = Registry.register(Polianka.Registry, {:topic, id}, nil)
      {:ok, id}
    end

    @impl true
    def handle_call(:info, _from, id) do
      Process.sleep(150)
      {:reply, {:ok, %{connected: true}}, id}
    end
  end

  test "ten slow topics are counted online in about one wait, not ten" do
    ids = for i <- 1..10, do: "b145-#{System.unique_integer([:positive])}-#{i}"
    for id <- ids, do: start_supervised!(%{id: id, start: {SlowTopic, :start_link, [id]}})

    {us, text} = :timer.tc(fn -> MetricsController.text() end)

    assert text =~ ~r/polianka_topics_online (\d+)/
    [_, n] = Regex.run(~r/polianka_topics_online (\d+)/, text)
    assert String.to_integer(n) >= 10
    assert us < 1_000_000
  end
end
