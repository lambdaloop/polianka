defmodule Polianka.LintTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Polianka.Lint

  # fixtures are the shapes behind the crash fixes: to_string on a map-shaped ledger value and a bare rescue
  test "flags to_string and interpolation on ledger values" do
    src = """
    defmodule Fx do
      def a(why), do: to_string(why)
      def b(e), do: Kernel.to_string(e["done_when"])
      def c(item), do: "item: \#{item.takeaway}"
      def d(notdone), do: "left: \#{notdone}"
      def ok(n), do: "count \#{n}" <> to_string(n)
    end
    """

    assert [
             {:ledger_to_string, _, 2, _},
             {:ledger_to_string, _, 3, _},
             {:ledger_to_string, _, 4, _},
             {:ledger_to_string, _, 5, _}
           ] =
             Lint.scan_source(src, "fx.ex")
  end

  test "flags a bare rescue but not a named one" do
    src = """
    defmodule Fx do
      def a do
        risky()
      rescue
        _ -> nil
      end

      def b do
        try do
          risky()
        rescue
          e in RuntimeError -> {:error, e}
        end
      end

      def c do
        try do
          risky()
        rescue
          _ -> :swallowed
        end
      end
    end
    """

    assert [{:bare_rescue, "fx.ex", 5, _}, {:bare_rescue, "fx.ex", 20, _}] = Lint.scan_source(src, "fx.ex")
  end

  test "a local defp g/2 is a finding" do
    src =
      "defmodule G do\n  defp g(m, k), do: m[k]\n  defp g(m, k) when is_map(m), do: m[k]\n  defp h(a, b), do: {a, b}\nend\n"

    assert [{:local_g, "fx.ex", 2, _}, {:local_g, "fx.ex", 3, _}] = Lint.scan_source(src, "fx.ex")
  end

  test "a public def g/2 or g/3 is a finding outside the shared readers" do
    src = "defmodule G do\n  def g(m, k), do: m[k]\n  def g(m, k, d \\\\ nil), do: m[k] || d\nend\n"

    assert [{:local_g, "fx.ex", 2, _}, {:local_g, "fx.ex", 3, _}] = Lint.scan_source(src, "fx.ex")
    assert [] = Lint.scan_source(src, "lib/polianka_web/components/data.ex")
    assert [] = Lint.scan_source(src, "lib/polianka/projection/util.ex")
  end

  test "clean source and unparsable source produce no findings" do
    assert Lint.scan_source("defmodule Ok do\n  def a(x), do: x\nend\n") == []
    assert Lint.scan_source("defmodule Broken do\n  def (") == []
  end

  test "lib has no findings beyond the baseline" do
    base = Lint.read_baseline()
    over = for {k, n} <- Lint.counts(Lint.scan("lib")), n > Map.get(base, k, 0), do: {k, n}
    assert over == []
  end
end
