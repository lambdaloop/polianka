defmodule Polianka.Commands.ParityTickTest do
  use ExUnit.Case, async: false

  alias Polianka.Commands.Parity

  setup do
    dir = Path.join(System.tmp_dir!(), "pe_parity_tick_#{System.unique_integer([:positive])}")
    Application.put_env(:polianka, :parity_dir, dir)
    on_exit(fn -> Application.delete_env(:polianka, :parity_dir) end)
    {:ok, dir: dir}
  end

  defp st, do: %{topic: "tick-t1", proj: Polianka.Projection.new(), commands: %{"c9" => %{"status" => "ok"}}}

  test "a tick that finds a difference writes one JSON line with the stdlib encoder", %{dir: dir} do
    assert :ok = Parity.tick(st())
    lines = dir |> Path.join("commands.jsonl") |> File.read!() |> String.split("\n", trim: true)
    assert [row | _] = Enum.map(lines, &JSON.decode!/1)
    assert %{"id" => "c9", "topic" => "tick-t1"} = row
  end

  test "a tick whose log cannot be written is logged and dropped, never raised", %{dir: dir} do
    File.mkdir_p!(Path.dirname(dir))
    File.write!(dir, "a file where the directory should be")
    before = Polianka.Counters.count("parity_tick")

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok = Parity.tick(st())
      end)

    assert log =~ "parity tick failed for \"tick-t1\""
    assert Polianka.Counters.count("parity_tick") == before + 1
  end
end
