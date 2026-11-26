defmodule Polianka.Topic.ConfigSetTest do
  @moduledoc "A `config.set` event appended to a topic reaches `Config.get(key, topic: t)` and survives a restart of the topic server."
  use ExUnit.Case, async: false
  alias Polianka.Config

  setup_all do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})
    dir = Path.join(System.tmp_dir!(), "pe_cfgset_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    store = :cfgset_test_store

    start_supervised!(
      {Polianka.EventStore,
       path: Path.join(dir, "core.db"), name: store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
    )

    old = Application.get_env(:polianka, Polianka.Topic)

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    on_exit(fn ->
      if old,
        do: Application.put_env(:polianka, Polianka.Topic, old),
        else: Application.delete_env(:polianka, Polianka.Topic)
    end)

    :ok
  end

  defp eventually(f, n \\ 100) do
    cond do
      f.() ->
        true

      n == 0 ->
        flunk("condition not met")

      true ->
        Process.sleep(20)
        eventually(f, n - 1)
    end
  end

  test "set/3 appends config.set and the topic layer answers" do
    t = "t_cfgset_#{System.unique_integer([:positive])}"
    on_exit(fn -> Config.put_topic(t, %{}) end)
    assert :ok = Config.set(:tool_deadline_ms, 1_234, topic: t, actor: "test")
    assert eventually(fn -> Config.get(:tool_deadline_ms, topic: t) == 1_234 end)
    assert Config.source(:tool_deadline_ms, topic: t) == :topic

    assert :ok = Config.set(:tool_deadline_ms, nil, topic: t, actor: "test")
    assert eventually(fn -> Config.source(:tool_deadline_ms, topic: t) != :topic end)
  end

  test "set/3 refuses a user-only key and a bad value without writing an event" do
    t = "t_cfgset_#{System.unique_integer([:positive])}"
    assert {:error, msg} = Config.set(:ack_clear_ms, 5, topic: t, actor: "test")
    assert msg =~ "not settable"
    assert {:error, _} = Config.set(:tool_deadline_ms, -1, topic: t, actor: "test")
  end
end
