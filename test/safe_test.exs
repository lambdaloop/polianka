defmodule Polianka.SafeTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Polianka.{Counters, Safe, Topic}

  setup do
    Counters.reset()
    on_exit(fn -> Counters.reset() end)
  end

  test "a value passes through" do
    assert Safe.run(:t, fn -> 5 end, :d) == 5
    assert Counters.count(:t) == 0
  end

  test "a raise, a throw and an exit give the default, a log line and a count" do
    log =
      capture_log(fn ->
        assert Safe.run(:t_raise, fn -> raise "boom" end, :d) == :d
        assert Safe.run(:t_throw, fn -> throw(:x) end, :d) == :d
        assert Safe.run(:t_exit, fn -> exit(:gone) end, :d) == :d
      end)

    assert log =~ "t_raise" and log =~ "boom"
    assert log =~ "t_throw" and log =~ "t_exit"
    assert Counters.count(:t_raise) == 1
    assert Counters.count(:t_exit) == 1
  end

  test "no bare rescue is left in lib" do
    hits =
      Path.wildcard("lib/**/*.ex")
      |> Enum.flat_map(fn f ->
        for {l, i} <- Enum.with_index(File.read!(f) |> String.split("\n"), 1),
            l =~ ~r/rescue\s+_\s*->/,
            not (l =~ "`try do"),
            do: "#{f}:#{i}"
      end)

    assert hits == []
  end

  test "a topic call that times out returns {:error, :timeout}, logs and counts" do
    id = "t_safe_timeout_#{System.unique_integer([:positive])}"
    {:ok, pid} = Agent.start_link(fn -> 0 end, name: Topic.via(id))
    :ok = :sys.suspend(pid)

    log =
      capture_log(fn ->
        assert {:error, :timeout} = Topic.append(id, [%{"type" => "post.created", "payload" => %{}}], 50)
      end)

    :ok = :sys.resume(pid)
    assert log =~ "timed out after 50 ms"
    assert Counters.count(:topic_call_timeout) == 1
  end
end
