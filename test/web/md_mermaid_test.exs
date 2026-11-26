defmodule PoliankaWeb.MdMermaidTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.SessionLive.{Md, Components}

  defp html(t), do: t |> Md.html() |> Phoenix.HTML.safe_to_string()

  test "a mermaid fence becomes a drawable block that keeps its escaped source" do
    h = html("before\n\n```mermaid\nflowchart TB\n  A-->B<script>\n```\n")
    assert h =~ ~r/<div class="mmd" id="mmd-[0-9a-f]{12}" phx-update="ignore" data-mermaid>/
    assert h =~ "A--&gt;B&lt;script&gt;"
    refute h =~ "<script>"
    # same source, same id (stable across renders); other fences stay code
    assert Regex.run(~r/mmd-[0-9a-f]+/, h) ==
             Regex.run(~r/mmd-[0-9a-f]+/, html("```mermaid\nflowchart TB\n  A-->B<script>\n```"))

    assert html("```elixir\nx = 1\n```") =~ ~s(<pre><code class="language-elixir">)
  end

  test "markdown images: hub blobs and web urls inline, local paths a chip, no attribute injection" do
    assert html("![plot](/blob/abc123/d/view1600)") =~ ~s(<img class="md-img" src="/blob/abc123/d/view1600" alt="plot")
    assert html("see ![x](https://e.org/a.png) here") =~ ~s(src="https://e.org/a.png")
    h = html("![shot](/tmp/out/a.png)")
    assert h =~ "md-imgpath" and h =~ "/tmp/out/a.png"
    refute h =~ "<img"
    refute html(~s|![a" onerror="x](https://e.org/a.png)|) =~ ~s(" onerror=")
    assert html("[link](https://e.org)") =~ ~s(<a href="https://e.org")
  end

  test "entry images render as thumbnails opening the original" do
    sha = String.duplicate("ab", 32)

    e = %{
      kind: "tool_result",
      body: %{
        text: "done",
        tool: %{name: "read"},
        images: [%{"blob" => sha, "mime" => "image/png"}, %{"blob" => "../etc"}]
      }
    }

    h = render_component(&Components.entry/1, e: e, id: "e-1")
    assert h =~ ~s(src="/blob/#{sha}/d/thumb480")
    assert h =~ ~s(href="/blob/#{sha}")
    refute h =~ "../etc"
    a = %{kind: "assistant_text", body: %{text: "hi"}}
    refute render_component(&Components.entry/1, e: a, id: "e-2") =~ "timgs"
  end
end
