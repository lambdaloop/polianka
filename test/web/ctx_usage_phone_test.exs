defmodule PoliankaWeb.CtxUsagePhoneTest do
  use ExUnit.Case, async: true

  # on phones the composer's context usage keeps its bar + percent: it must not flex-shrink to 0 px when
  # Stop / Steer take the room, and the rule must come after the generic .ctxu{flex:1 1 0} and hide-phone rules
  test "phone composer keeps the context usage bar and percent visible" do
    css = File.read!("priv/static/core.css")
    keep = ":is(.qchat,.sessmain) .composer .box .bar .ctxu{flex:none;gap:4px}"
    pct = ":is(.qchat,.sessmain) .composer .box .bar .ctxu .ctxu-p{display:inline}"
    assert {k, _} = :binary.match(css, keep)
    assert {p, _} = :binary.match(css, pct)
    {base, _} = :binary.match(css, ":is(.qchat,.sessmain) .composer .box .bar .ctxu{display:flex")
    {hide, _} = :binary.match(css, ".hide-phone{display:none}")
    assert k > base and p > hide
  end
end
