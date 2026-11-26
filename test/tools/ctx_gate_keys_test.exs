defmodule Polianka.Tools.CtxGateKeysTest do
  use ExUnit.Case, async: true

  test "the session ctx carries actor, Lili's latest words and the settle time into tool frames" do
    h = %{"text" => "mark stuff as done", "at" => 123}
    ctx = Polianka.Tools.Ctx.build("s1", "t1", nil, "manager", actor: "human", last_human: h, last_settled_at: 100)
    assert ctx.actor == "human"
    assert ctx.last_human == h
    assert ctx.last_settled_at == 100
  end

  test "the complete gate matches Lili's phrasing" do
    re =
      ~r/(\b(complete[ds]?|done|finish(ed)?|resolved?|close[ds]?|wrap(ped)?\s+(it\s+)?up|mark\s+(it\s+)?(as\s+)?(complete|done|resolved))\b|✔|✅)/iu

    for t <- ["mark stuff as done", "okay mark it done", "these are finished"], do: assert(t =~ re)
  end
end
