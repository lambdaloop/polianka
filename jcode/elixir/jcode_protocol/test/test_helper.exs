ExUnit.start()

defmodule JcodeProtocol.TestFixtures do
  @moduledoc false

  def dir, do: Path.join(Path.dirname(JcodeProtocol.Schema.path()), "fixtures")

  def names, do: dir() |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".json")) |> Enum.sort()

  def read!(name), do: dir() |> Path.join(name) |> File.read!()

  def json!(name), do: name |> read!() |> JSON.decode!()

  @doc "`hello.req.rust.json` => {\"hello\", \"req\", \"rust\"}, `task.progress.ev.json` => {\"task.progress\", \"ev\", nil}."
  def parse_name(name) do
    parts = name |> String.trim_trailing(".json") |> String.split(".")
    i = Enum.find_index(parts, &(&1 in ~w(req res ev)))
    {type, [kind | variant]} = Enum.split(parts, i)
    {Enum.join(type, "."), kind, List.first(variant)}
  end
end
