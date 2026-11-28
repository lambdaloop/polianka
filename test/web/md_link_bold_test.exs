defmodule PoliankaWeb.MdLinkBoldTest do
  use ExUnit.Case, async: true
  alias PoliankaWeb.SessionLive.Md

  defp html(t), do: t |> Md.html() |> Phoenix.HTML.safe_to_string()

  defp balanced?(h) do
    for tag <- ~w(strong em a del code), reduce: true do
      ok -> ok and length(Regex.scan(~r/<#{tag}[\s>]/, h)) == length(Regex.scan(~r/<\/#{tag}>/, h))
    end
  end

  test "a bare url in bold stays one link inside one bold, with balanced tags" do
    h = html("open **http://karashchukl-ws1.hhmi.org:44117/** now")
    assert h =~ ~s(<strong><a href="http://karashchukl-ws1.hhmi.org:44117/")
    assert h =~ ~s(>http://karashchukl-ws1.hhmi.org:44117/</a></strong>)
    refute h =~ "**"
    assert balanced?(h)
  end

  test "a labelled link in bold and emphasis markers in an href stay intact" do
    h = html("**[the page](http://h:1/a_b_c*d)** and _x_")
    assert h =~ ~s(<strong><a href="http://h:1/a_b_c*d")
    assert h =~ "<em>x</em>"
    assert balanced?(h)
  end

  test "control characters in the text cannot forge stash markers" do
    h = html("a `code` \u0000 b \u0002 c \u0001 [x](http://h:1/)")
    assert h =~ "<code>code</code>"
    refute h =~ <<0>>
    refute h =~ <<2>>
    assert balanced?(h)
  end

  test "a pin script escapes the node id" do
    js = PoliankaWeb.SessionLive.Model.pin_script("x\"</script>") |> Phoenix.HTML.safe_to_string()
    assert length(String.split(js, "</script>")) == 2
    assert js =~ "<\\/script>"
  end
end
