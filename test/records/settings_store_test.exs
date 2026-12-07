defmodule Polianka.Records.SettingsStoreTest do
  # a topic node runs no Polianka.EventStore: the settings hooks there read the topic's own topic.db, and a default
  # of the hub's store name failed every read live ("settings_mode: records read failed: {:down, :noproc}")
  use ExUnit.Case, async: false

  alias Polianka.Records.Settings
  alias Polianka.Topic.Store

  setup do
    opts = Polianka.Config.module_opts(Settings)
    Polianka.Config.put_module_opts(Settings, Keyword.delete(opts, :store))

    on_exit(fn ->
      Polianka.Config.put_module_opts(Settings, opts)
      Store.put_core("t_settings_store")
    end)
  end

  test "the store of a topic that has its own file is that file, else the core store" do
    assert Settings.store("t_settings_store") == Polianka.Topic.store_name()
    :ok = Store.put_file("t_settings_store", {:via, Registry, {:fake, "t_settings_store"}})
    assert Settings.store("t_settings_store") == {:via, Registry, {:fake, "t_settings_store"}}
  end
end
