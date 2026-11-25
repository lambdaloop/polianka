defmodule Polianka.BoundaryFramesTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Polianka.Boundary.{EdgeFrame, JcodeFrame}

  for {mod, key} <- [{EdgeFrame, "t"}, {JcodeFrame, "ev"}] do
    @mod mod
    @key key

    test "#{inspect(mod)} keeps unknown keys in extra and round-trips" do
      assert {:ok, f} = @mod.parse(%{@key => "x", "a" => 1})
      assert f.extra == %{"a" => 1}
      assert @mod.to_map(f) == %{@key => "x", "a" => 1}
      assert {:ok, _} = @mod.parse(%{String.to_existing_atom(@key) => "x"})
    end

    test "#{inspect(mod)} names the missing key" do
      assert {:error, {:missing, @key}} = @mod.parse(%{"a" => 1})
      assert {:error, {:missing, @key}} = @mod.parse(%{@key => 3})
      assert {:error, :not_a_map} = @mod.parse(nil)
      assert {:error, :not_a_map} = @mod.parse(%URI{})
    end

    property "#{inspect(mod)} never raises" do
      check all(t <- term_gen(), max_runs: 200) do
        assert match?({:ok, _}, @mod.parse(t)) or match?({:error, _}, @mod.parse(t))
      end
    end
  end

  defp term_gen do
    StreamData.one_of([
      StreamData.constant(nil),
      StreamData.integer(),
      StreamData.string(:printable),
      StreamData.map_of(
        StreamData.one_of([StreamData.string(:alphanumeric), StreamData.atom(:alphanumeric)]),
        StreamData.one_of([
          StreamData.integer(),
          StreamData.string(:printable),
          StreamData.constant(nil),
          StreamData.list_of(StreamData.integer())
        ])
      )
    ])
  end
end
