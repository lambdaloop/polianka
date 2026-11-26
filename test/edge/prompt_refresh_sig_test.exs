defmodule Polianka.Edge.PromptRefreshSigTest do
  use ExUnit.Case, async: true
  alias Polianka.Edge.Runtime

  test "waits' ages don't count as a change of the dynamic sections" do
    a = "Who waits on whom:\n- fix waits on manager · 6m (message s_1): hi"
    b = "Who waits on whom:\n- fix waits on manager · 1h5m (message s_1): hi"
    c = "Who waits on whom:\n- fix waits on manager · 7m (message s_2): other"
    assert Runtime.dyn_sig(a) == Runtime.dyn_sig(b)
    refute Runtime.dyn_sig(a) == Runtime.dyn_sig(c)
  end

  test "a prompt refresh is a separate system reminder, never part of Lili's message" do
    r =
      Runtime.put_refresh(
        %{"type" => "prompt", "message" => "Lili's words"},
        "Who waits on whom:\n\n- fix waits on manager · 6m"
      )

    assert r["message"] == "Lili's words"
    assert r["reminder"] =~ "[polianka prompt_refresh]"
    refute r["reminder"] =~ "\n\n"
    # the session sends it as jcode's system_reminder; the content (and the user event) stay her text
    msg = %{"text" => r["message"], "reminder" => r["reminder"]}
    req = Polianka.Session.Server.with_reminder(%{req: "send_message", content: "Lili's words"}, msg)
    assert req.system_reminder == r["reminder"] and req.content == "Lili's words"
    assert Polianka.Session.Server.with_reminder(%{req: "x"}, "plain") == %{req: "x"}
  end
end
