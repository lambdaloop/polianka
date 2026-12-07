defmodule Polianka.LintTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Polianka.Lint

  # fixtures are the shapes behind the crash fixes: to_string on a map-shaped ledger value and a bare rescue
  test "flags to_string and interpolation on ledger values" do
    src = """
    defmodule Fx do
      def a(e), do: to_string(e["why"])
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

  # a bare `why` is the error reason of {:error, why} or `kind, why ->`, and inspect renders any term
  test "does not flag an error reason named why or anything under inspect" do
    src = """
    defmodule Fx do
      def a({:error, why}), do: "failed: \#{why}" <> to_string(why)
      def b(e), do: "bad: \#{inspect(e.why)} \#{Kernel.inspect(e["takeaway"], limit: 5)}"
      def c(k, why), do: "crash: \#{Exception.format(k, why)}"
      def d(r), do: "reuse: \#{r.why}"
    end
    """

    assert [{:ledger_to_string, _, 5, msg}] = Lint.scan_source(src, "fx.ex")
    assert msg =~ "`why`"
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

  describe "state_write" do
    setup do
      on_exit(fn -> Process.delete(:raw_write_allow) end)
      Process.put(:raw_write_allow, %{"lib/polianka/ok.ex" => [:log]})
      :ok
    end

    defp rules(src, path), do: for({:state_write, _, line, _} <- Lint.scan_source(src, path), do: line)

    test "every raw write primitive and the removed Persist helpers are findings" do
      src = """
      defmodule Fx do
        def a, do: File.write("f", "x")
        def b, do: File.cp("a", "b")
        def c, do: File.touch!("f")
        def d, do: File.ln_s("a", "b")
        def e, do: Fs.write("f", "x")
        def f, do: Polianka.EventStore.Fsync.write_atomic("f", "x")
        def g, do: :file.write_file("f", "x")
        def h, do: File.open("f", [:write, :binary])
        def i, do: Polianka.Persist.write_plain("f", "x")
        def j, do: Polianka.Persist.append!("f", "x")
        def k, do: Polianka.Persist.rename("a", "b")
        def l, do: File.open("f", [:read])
        def m, do: File.read("f")
      end
      """

      assert rules(src, "lib/polianka/fx.ex") == Enum.to_list(2..12)
    end

    test "Persist.Raw needs a literal class the file's allowlist entry names" do
      src = """
      defmodule Fx do
        def a, do: Polianka.Persist.Raw.append(:log, "f", "x")
        def b, do: Polianka.Persist.Raw.write(:export, "f", "x")
        def c(cls), do: Polianka.Persist.Raw.write(cls, "f", "x")
      end
      """

      assert rules(src, "lib/polianka/ok.ex") == [3, 4]
      assert rules(src, "lib/polianka/other.ex") == [2, 3, 4]
    end

    test "the Persist modules, Mix tasks, Fsync, Fs and Config are exempt" do
      src = "defmodule Fx do\n  def a, do: File.write(\"f\", \"x\")\nend\n"

      for p <- ["lib/polianka/persist/raw.ex", "lib/polianka/persist.ex", "lib/mix/tasks/x.ex", "lib/polianka/fs.ex"] do
        assert rules(src, p) == [], p
      end
    end

    test "the real tree has no write outside Persist or its allowlist" do
      Process.delete(:raw_write_allow)
      assert [] = Lint.scan("lib") |> Enum.filter(&(elem(&1, 0) == :state_write))
    end

    test "dropping a file from the allowlist makes its raw writes findings" do
      allow = Map.delete(Lint.raw_allow(), "lib/polianka/slow_log.ex")
      Process.put(:raw_write_allow, allow)
      assert [_ | _] = Lint.scan_file("lib/polianka/slow_log.ex") |> Enum.filter(&(elem(&1, 0) == :state_write))
    end
  end
end
