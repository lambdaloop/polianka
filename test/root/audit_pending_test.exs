defmodule Polianka.Root.AuditPendingTest do
  use ExUnit.Case, async: true

  alias Polianka.Root.Server.Sweeps

  test "B130: every session throttled inside the window is a suspect of the deferred scan" do
    n = 1_700_000_000_000
    st = %{o: %{audit: %{repo: "/nowhere"}, now: fn -> n end}, obl: %{"audit_at" => n - 1_000}}

    st = Sweeps.audit(st, "s1", false)
    st = Sweeps.audit(st, "s2", false)
    st = Sweeps.audit(st, "s1", false)

    assert Enum.sort(st.audit_pending) == ["s1", "s2"]
    assert is_reference(st.audit_t)
    Process.cancel_timer(st.audit_t)
  end
end
