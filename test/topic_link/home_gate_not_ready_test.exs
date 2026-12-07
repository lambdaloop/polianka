defmodule Polianka.TopicLink.HomeGateNotReadyTest do
  # the topic_home start gate on a node whose event store is not up yet (no process under the store's name): not
  # ready, the old path (true), said once at debug, never a "could not read the store" warning
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Polianka.TopicLink.HomeRec

  @key {HomeRec, :store_not_ready_logged}

  setup do
    level = Logger.level()
    Logger.configure(level: :debug)
    :persistent_term.erase(@key)

    on_exit(fn ->
      Logger.configure(level: level)
      :persistent_term.erase(@key)
    end)
  end

  test "a gate call before the store starts falls back to the old path and logs at debug once" do
    # credo:disable-for-next-line Credo.Check.Warning.UnsafeToAtom
    store = :"rec_home_store_not_started_#{System.unique_integer([:positive])}"
    assert Process.whereis(store) == nil

    log =
      capture_log([level: :debug], fn ->
        for t <- ~w(t1 t2 t3), do: assert(HomeRec.may_start?(t, store: store, host: "a"))
      end)

    refute log =~ "could not read the store"
    refute log =~ "[warning]"
    assert [_] = Regex.scan(~r/store not ready/, log)
  end
end
