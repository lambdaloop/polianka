defmodule Polianka.Records.WatchStoreTest do
  # a topic node runs no Polianka.EventStore: the watch hub there must read its switch from the topic's own
  # topic.db, else every node watch stays old whatever the switch says (shared-edits J, watches cfg store/topic)
  use ExUnit.Case, async: false

  alias Polianka.Edge.Runtime.{HostDeps, Hosts}
  alias Polianka.Topic.Store

  @topic "t_watch_store"
  @file_store {:via, Registry, {:fake, @topic}}

  setup do
    on_exit(fn -> Store.put_core(@topic) end)
    root = Path.join(System.tmp_dir!(), "watch_store_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp hub_store, do: Process.whereis(Polianka.EventStore) && Polianka.EventStore

  test "the watch cfg of a topic with its own file uses that file, else the hub store" do
    assert HostDeps.watches(%{}, @topic).records_store == hub_store()
    :ok = Store.put_file(@topic, @file_store)
    assert HostDeps.watches(%{}, @topic).records_store == @file_store
    assert HostDeps.watches(%{}).records_store == hub_store()
    # an explicit store still wins
    assert HostDeps.watches(%{records_store: :x}, @topic).records_store == :x
  end

  test "the topic's watch hub gets the topic's file store and the topic", c do
    :ok = Store.put_file(@topic, @file_store)
    {:ok, {_, children}} = Hosts.init(topic: @topic, root: c.root)
    %{start: {Polianka.Watches, :start_link, [opts]}} = Enum.find(children, &(&1.id == :watches))
    assert opts[:cfg].topic == @topic
    assert opts[:cfg].records_store == @file_store
  end
end
