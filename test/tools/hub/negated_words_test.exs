defmodule Polianka.Tools.Hub.NegatedWordsTest do
  use ExUnit.Case, async: true

  alias Polianka.Tools.Hub.Common

  @complete ~r/\b(complete[ds]?|done|finish(ed)?)\b/iu

  defp asked?(text),
    do: Common.human_asked?(%{last_human: %{"text" => text, "at" => 2}, last_settled_at: 1}, @complete, negations: true)

  test "B112: a negated word is not a request, a plain one is" do
    assert asked?("please mark it complete")
    assert asked?("it is done, thanks")
    refute asked?("do not complete it yet")
    refute asked?("it's not done")
    refute asked?("don't finish this")
    refute asked?("not yet done")
    assert asked?("not yet, but then finish it")
  end

  test "without the option the old matching stays" do
    ctx = %{last_human: %{"text" => "do not complete it", "at" => 2}, last_settled_at: 1}
    assert Common.human_asked?(ctx, @complete)
  end
end
