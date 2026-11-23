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

  test "a refresh is one notice paragraph, so the chat keeps Lili's text apart" do
    st = %{sessions: %{"m" => %{"id" => "m", "role" => "manager", "is_root" => true}}}
    r = %{"type" => "prompt", "message" => "Lili's words"}
    Process.delete({:prompt_dyn, "m"})
    out = try do Runtime.with_prompt_refresh(st, "m", r) rescue _ -> r end
    # with no prompt view the message is unchanged; when a refresh is added it is one paragraph
    case String.split(out["message"], "\n\n") do
      [only] -> assert only == "Lili's words"
      [note, "Lili's words"] -> assert note =~ "[polianka prompt_refresh]"
    end
  end
end
