defmodule Polianka.Records.KindsJsonTest do
  use ExUnit.Case, async: true

  alias Polianka.Records.{Kinds, Record, Store}

  @json Path.expand("../../priv/records/kinds.json", __DIR__)
  @examples Path.expand("fixtures/records", __DIR__)

  # Kinds added by other tests through Kinds.put_test_kinds/1 are not part of the contract.
  defp contract_kinds do
    Map.drop(Kinds.all(), Map.keys(:persistent_term.get({Kinds, :test}, %{})))
  end

  defp json_form(kinds) do
    Map.new(kinds, fn {k, spec} ->
      {k, spec |> Map.take([:home, :shape, :deciders, :owners, :lane]) |> JSON.encode!() |> JSON.decode!()}
    end)
  end

  test "priv/records/kinds.json matches Polianka.Records.Kinds" do
    %{"schema_v" => 1, "kinds" => kinds} = @json |> File.read!() |> JSON.decode!()
    expected = json_form(contract_kinds())

    assert kinds == expected, """
    priv/records/kinds.json is out of date with Polianka.Records.Kinds. Regenerate the "kinds" object from:

        mix run --no-start -e 'IO.puts(JSON.encode!(Polianka.Records.Kinds.all()))'
    """
  end

  test "every kind has one example record, and it is valid and writable" do
    files = @examples |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()
    assert Enum.map(files, &Path.rootname/1) == contract_kinds() |> Map.keys() |> Enum.sort()

    {:ok, db} = Exqlite.Sqlite3.open(":memory:")
    Polianka.Records.Sql.create!(db)
    store = {:conn, db}

    for file <- files do
      map = @examples |> Path.join(file) |> File.read!() |> JSON.decode!()
      assert {:ok, %Record{kind: kind} = r} = Record.from_map(map), file
      assert kind == Path.rootname(file)
      assert Kinds.decider?(kind, r.writer), "#{file}: writer #{r.writer} is not a decider of #{kind}"
      assert Kinds.owner_role?(kind, r.owner), "#{file}: owner #{r.owner} is not an owner role of #{kind}"
      assert r.half == if(Kinds.get(kind).shape == :wanted, do: "wanted", else: "request"), file

      fields = %{topic: r.topic, owner: r.owner, data: r.data}
      op = if r.half == "wanted", do: {:want, kind, r.id, fields}, else: {:request, kind, r.id, fields}
      assert {:ok, [written]} = Store.write(store, r.writer, [op]), file

      assert Map.take(written, [:kind, :id, :half, :topic, :owner, :state, :data]) ==
               Map.take(r, [:kind, :id, :half, :topic, :owner, :state, :data])
    end
  end
end
