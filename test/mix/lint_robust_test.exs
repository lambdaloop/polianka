defmodule Mix.Tasks.Lint.RobustTest do
  use ExUnit.Case, async: true
  alias Mix.Tasks.Lint.Robust

  test "each fragile construct is counted, comment lines are not" do
    src = """
    defmodule X do
      # Process.sleep(10) in a comment
      def a, do: GenServer.call(:s, :ping)
      def b, do: GenServer.call(:s, {:ping, 1}, 5_000)
      def c, do: receive(do: (_ -> 1), after: :infinity)
      def d, do: Process.sleep(5)
      def e, do: Task.start(fn -> :ok end)
      def f, do: File.write!("/tmp/x", "y")
      def g do
        1
      rescue
        _ -> 2
      end
      def h do
        1
      rescue
        _ ->
          Logger.warning("h failed")
          2
      end
    end
    """

    assert Robust.count(src) == %{call_no_timeout: 1, infinity: 1, sleep: 1, spawn: 1, file_write: 1, rescue_silent: 1}
  end

  test "Persist may write files" do
    assert Robust.count(~s|File.write!("a", "b")|, "lib/polianka/persist.ex") == %{}
  end

  test "a count above the baseline fails, a lower one and an equal one pass, a new file allows zero" do
    base = %{"lib/a.ex" => %{sleep: 2}}
    assert Robust.compare(%{"lib/a.ex" => %{sleep: 2}}, base) == []
    assert Robust.compare(%{"lib/a.ex" => %{sleep: 1}}, base) == []
    assert Robust.compare(%{"lib/a.ex" => %{sleep: 3}}, base) == [{"lib/a.ex", :sleep, 2, 3}]
    assert Robust.compare(%{"lib/b.ex" => %{infinity: 1}}, base) == [{"lib/b.ex", :infinity, 0, 1}]
  end

  test "the tree is at or under its baseline" do
    base = "lint/robust_baseline.exs" |> Code.eval_file() |> elem(0)
    assert Robust.compare(Robust.scan("lib"), base) == []
  end
end
