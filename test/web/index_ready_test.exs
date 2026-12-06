defmodule PoliankaWeb.IndexReadyTest do
  use ExUnit.Case, async: false

  alias Polianka.Core.Indexes

  setup do
    if Process.whereis(Indexes), do: :ok, else: start_supervised!({Indexes, store: nil, rebuild: false})
    :ets.delete(:polianka_session_index, :ready)
    :ok
  end

  test "a boot rebuild the store cut short leaves the index not ready" do
    send(Process.whereis(Indexes), {:rebuilt, :error})
    _ = :sys.get_state(Indexes)
    refute Indexes.ready?()
  end

  test "a boot rebuild that read the store to its end makes the index ready" do
    send(Process.whereis(Indexes), {:rebuilt, 3})
    _ = :sys.get_state(Indexes)
    assert Indexes.ready?()
  end
end
