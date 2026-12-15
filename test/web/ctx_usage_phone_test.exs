defmodule PoliankaWeb.CtxUsagePhoneTest do
  use ExUnit.Case, async: true

  # on phones the composer's context usage keeps its numbers (no bar, no percent): it must not flex-shrink to
  # 0 px when Stop / Steer take the room, and the rule must come after the generic .ctxu{flex:1 1 0}
  # and the hide-phone rules
  test "phone composer keeps the context usage numbers visible, without the bar or a percent" do
    css = File.read!("priv/static/core.css")
    keep = ":is(.qchat,.sessmain) .composer .box .bar .ctxu{flex:none;gap:4px}"
    nobar = ":is(.qchat,.sessmain) .composer .box .bar .ctxu .ctxu-b{display:none}"
    assert {k, _} = :binary.match(css, keep)
    assert {_, _} = :binary.match(css, nobar)
    refute css =~ ".ctxu .ctxu-t{display:none}"
    {base, _} = :binary.match(css, ":is(.qchat,.sessmain) .composer .box .bar .ctxu{display:flex")
    {hide, _} = :binary.match(css, ".hide-phone{display:none}")
    assert k > base and k > hide
  end
end
