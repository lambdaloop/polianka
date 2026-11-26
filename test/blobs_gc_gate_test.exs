defmodule Polianka.Blobs.GcGateTest do
  use ExUnit.Case, async: false
  alias Polianka.Blobs.Gc

  test "apply: true does nothing unless blob_gc_apply is configured (off on the live node)" do
    prev = Application.get_env(:polianka, :blob_gc_apply)
    Polianka.Config.put_test(:blob_gc_apply, false)
    on_exit(fn -> Polianka.Config.put_test(:blob_gc_apply, prev) end)
    refute Gc.apply?(apply: true)
    Polianka.Config.put_test(:blob_gc_apply, true)
    assert Gc.apply?(apply: true)
    refute Gc.apply?([])
  end
end
