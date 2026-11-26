defmodule PoliankaWeb.PtableTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.{Ptable, TableController}
  alias PoliankaWeb.SessionLive.Md

  describe "markdown tables" do
    test "ptable shell, header, alignment from the separator, numeric columns" do
      h = Md.render("| name | n | note |\n|:--|--:|:-:|\n| a | 1 | x |\n| b | 22 | y |")
      assert h =~ ~s(<div class="ptable md" data-ptable="md">)
      assert h =~ ~s(<div class="tscroll"><table class="data"><thead><tr><th style="text-align:left">name</th>)
      assert h =~ ~s(<th class="num" style="text-align:right">n</th>)
      assert h =~ ~s(<td class="ctr" style="text-align:center">x</td>)
      assert h =~ ~s(<td class="num" style="text-align:right" data-sort="22.0">22</td>)
      assert h =~ "2 rows"
    end

    test "numeric columns without an alignment marker are right-aligned (num), text ones are not" do
      h = Md.render("| model | acc | time |\n|---|---|---|\n| x | 0.91 ± 0.02 | 12 s |\n| y | 0.88 | — |")
      assert h =~ ~s(<td class="num" data-sort="0.91">0.91 ± 0.02</td>)
      assert h =~ ~s(<td class="num" data-sort="12.0">12 s</td>)
      assert h =~ ~s(<td>x</td>)
    end

    test "inline code inside cells, including pipes in code and escaped pipes" do
      h = Md.render("| k | v |\n|---|---|\n| `a | b` | **bold** `<x>` |\n| c \\| d | e |")
      assert h =~ "<td><code>a | b</code></td>"
      assert h =~ "<td><strong>bold</strong> <code>&lt;x&gt;</code></td>"
      assert h =~ "<td>c | d</td>"
      refute h =~ "<x>"
    end

    test "wide tables scroll horizontally, short rows are padded, long ones cut" do
      cols = Enum.map_join(1..30, " | ", &"col#{&1}")

      h =
        Md.render(
          "| #{cols} |\n|#{String.duplicate("---|", 30)}\n| 1 | 2 |\n" <>
            "| " <> Enum.map_join(1..40, " | ", & &1) <> " |"
        )

      assert h =~ ~s(<div class="tscroll">)
      [_, body] = String.split(h, "<tbody>")
      [r1, r2 | _] = String.split(body, "</tr>")
      assert length(String.split(r1, "<td")) - 1 == 30
      assert length(String.split(r2, "<td")) - 1 == 30
      css = File.read!("priv/static/ptable.css")
      assert css =~ ".ptable .tscroll{overflow:auto"
    end

    test "long tables collapse behind a +N more rows toggle" do
      rows = Enum.map_join(1..30, "\n", &"| r#{&1} | #{&1} |")
      h = Md.render("| a | b |\n|---|---|\n" <> rows)
      assert h =~ ~s(<input type="checkbox" class="tmore-cb")
      assert h =~ "+15 more rows"
      assert length(String.split(h, ~s(<tr class="xrow">))) - 1 == 15
      short = Md.render("| a | b |\n|---|---|\n" <> Enum.map_join(1..16, "\n", &"| r#{&1} | #{&1} |"))
      refute short =~ "more rows"
    end
  end

  describe "number formats (TS fmt_number)" do
    test "defaults and d3-style formats" do
      assert Ptable.fmt_number(3) == "3"
      assert Ptable.fmt_number(2.0) == "2"
      assert Ptable.fmt_number(0.123456) == "0.1235"
      assert Ptable.fmt_number(12345.678) == "1.235e+4"
      assert Ptable.fmt_number(0.000012345) == "1.234e-5" or Ptable.fmt_number(0.000012345) == "1.235e-5"
      assert Ptable.fmt_number(0.9123, ".1%") == "91.2%"
      assert Ptable.fmt_number(0.5, "%") == "50%"
      assert Ptable.fmt_number(1_234_567.891, ",.2f") == "1,234,567.89"
      assert Ptable.fmt_number(-1234.5, ",d") == "-1,235" or Ptable.fmt_number(-1234.5, ",d") == "-1,234"
      assert Ptable.fmt_number(3.14159, ".2f") == "3.14"
      assert Ptable.fmt_number(123_456, ".2e") == "1.23e+5"
      assert Ptable.fmt_number(0.000123456, ".3g") == "0.000123"
      assert Ptable.fmt_number(7.6, "d") == "8"
    end

    test "num_value reads leading numbers" do
      assert Ptable.num_value("0.91 ± 0.02") == 0.91
      assert Ptable.num_value("3,400") == 3400.0
      assert Ptable.num_value("12 s") == 12.0
      assert Ptable.num_value("abc") == nil
      assert Ptable.num_value(nil) == nil
    end
  end

  describe "structured tables (hub_post/hub_result tables)" do
    @spec_t %{
      "title" => "Accuracy",
      "columns" => [
        "model",
        %{"name" => "acc", "format" => ".1%", "better" => "higher"},
        %{"name" => "latency", "unit" => "ms", "better" => "lower", "format" => ",.1f"},
        %{"name" => "params", "unit" => "M"}
      ],
      "rows" => [["base", 0.812, 1520.25, 110], ["large", 0.874, 3010.5, 340], ["tiny", 0.701, 450.0, 14]],
      "note" => "3 seeds, mean"
    }

    test "view: formats, alignment, best per better column, arrows" do
      v = Ptable.view(@spec_t)
      assert v.title == "Accuracy" and v.note == "3 seeds, mean" and v.local
      [m, acc, lat, par] = v.columns
      assert m["align"] == "left" and acc["align"] == "right" and par["align"] == "right"
      assert acc["arrow"] == "↑" and lat["arrow"] == "↓" and par["arrow"] == nil
      assert lat["unit"] == "ms"
      texts = Enum.map(v.rows, fn r -> Enum.map(r, & &1.text) end)

      assert texts == [
               ["base", "81.2%", "1,520.3", "110"],
               ["large", "87.4%", "3,010.5", "340"],
               ["tiny", "70.1%", "450.0", "14"]
             ]

      bests = for {r, i} <- Enum.with_index(v.rows), {c, j} <- Enum.with_index(r), c.best, do: {i, j}
      assert bests == [{1, 1}, {2, 2}]
    end

    test "rendered card: unit, arrow, best star class, note footnote, title" do
      h = render_component(&Ptable.ptable/1, t: Ptable.view(@spec_t))
      assert h =~ ~s(<span class="ttl">Accuracy</span>)
      assert h =~ ~s(latency<span class="unit">ms</span><span class="arr">↓</span>)
      assert h =~ ~r/<td class="num best"[^>]*>87.4%<\/td>/
      assert h =~ ~r/<td class="num best"[^>]*>450.0<\/td>/
      assert h =~ ~s(<div class="tnote">3 seeds, mean</div>)
      assert h =~ "3 rows"
      assert h =~ "★ best"
    end

    test "highlight false, single values and map rows" do
      v =
        Ptable.view(%{
          "columns" => [%{"name" => "a", "better" => "higher"}],
          "rows" => [[1], [2]],
          "highlight" => false
        })

      refute Enum.any?(List.flatten(v.rows), & &1.best)
      v = Ptable.view(%{"columns" => [%{"name" => "a", "better" => "higher"}], "rows" => [[1]]})
      refute Enum.any?(List.flatten(v.rows), & &1.best)
      v = Ptable.view(%{"columns" => ["k", "v"], "rows" => [%{"k" => "x", "v" => 1.5}]})
      assert Enum.map(hd(v.rows), & &1.text) == ["x", "1.5"]
      v = Ptable.view(%{"rows" => [%{"k" => "x"}]})
      assert hd(v.columns)["name"] == "k"
    end

    test "tables/1 renders each and collapses long ones" do
      rows = for i <- 1..20, do: ["r#{i}", i]
      h = render_component(&Ptable.tables/1, tables: [@spec_t, %{"columns" => ["k", "n"], "rows" => rows}])
      assert length(Regex.scan(~r/class="ptable[ "]/, h)) == 2
      assert h =~ "+12 more rows"
      assert h =~ ~s(<tr class="xrow">)
    end

    test "attachment views: inline meta.table, remote csv" do
      a = %{
        "kind" => "table",
        "blob" => "sha256:" <> String.duplicate("a", 64),
        "caption" => "cap",
        "meta" => %{"table" => @spec_t}
      }

      v = Ptable.attachment_view(a)
      assert v.local and v.sha == String.duplicate("a", 64)
      r = Ptable.attachment_view(%{"kind" => "file", "name" => "x.csv", "blob" => String.duplicate("b", 64)})
      refute r.local
      h = render_component(&Ptable.ptable/1, t: r)
      assert h =~ ~s(href="/table/#{String.duplicate("b", 64)}")
      assert Ptable.attachment_view(%{"kind" => "image", "name" => "a.png"}) == nil
    end
  end

  describe "CSV attachments" do
    test "csv parse: quotes, embedded commas/newlines, types" do
      {:ok, cols, rows} = TableController.parse("csv", "name,n,x\r\n\"a, b\",1,0.5\n\"q\"\"t\nz\",22,\n")
      assert Enum.map(cols, & &1["type"]) == ["VARCHAR", "BIGINT", "DOUBLE"]
      assert rows == [["a, b", 1, 0.5], ["q\"t\nz", 22, nil]]
      {:ok, _, [[1, "x"]]} = TableController.parse("tsv", "a\tb\n1\tx\n")
      {:ok, c, [[1, "[1]"]]} = TableController.parse("jsonl", ~s({"a":1,"b":[1]}\n))
      assert Enum.map(c, & &1["name"]) == ["a", "b"]
    end

    test "page: filter, sort (blanks last), offset/limit" do
      t = %{columns: [%{"name" => "k"}, %{"name" => "n"}], rows: [["a", 3], ["b", nil], ["c", 1], ["ab", 2]]}
      assert TableController.page(t, 0, 10, "n", false, nil).rows == [["c", 1], ["ab", 2], ["a", 3], ["b", nil]]
      assert TableController.page(t, 0, 10, "n", true, nil).rows |> hd() == ["a", 3]
      p = TableController.page(t, 1, 1, nil, false, "A")
      assert p.total == 2 and p.rows == [["ab", 2]]
    end
  end
end
