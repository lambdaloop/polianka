# Item 20: Sobelow gate. Reads `mix sobelow --format json --threshold low` on stdin and fails when a
# (confidence, type, file, variable) group has more findings than scripts/sobelow_baseline.txt allows.
# Line numbers are left out of the key on purpose: they shift whenever main edits a file, and Sobelow's
# own skip fingerprints include them.  Usage: mix sobelow ... | elixir scripts/sobelow_gate.exs [--update]
base = "scripts/sobelow_baseline.txt"
json = IO.read(:stdio, :eof)
start = :binary.match(json, "{") |> elem(0)
data = json |> binary_part(start, byte_size(json) - start) |> JSON.decode!()

rel = fn f ->
  case Regex.run(~r{((?:lib|config)/.*)$}, f || "") do
    [_, r] -> r
    _ -> f || "-"
  end
end

counts =
  for {conf, list} <- data["findings"], f <- list, reduce: %{} do
    acc ->
      key = Enum.join([String.replace(conf, "_confidence", ""), f["type"], rel.(f["file"]), f["variable"] || "-"], "\t")
      Map.update(acc, key, 1, &(&1 + 1))
  end

render = fn m -> m |> Enum.sort() |> Enum.map_join("", fn {k, n} -> "#{n}\t#{k}\n" end) end

if "--update" in System.argv() do
  File.write!(base, render.(counts))
  IO.puts("sobelow baseline written: #{Enum.sum(Map.values(counts))} findings in #{map_size(counts)} groups")
else
  old =
    for line <- File.read!(base) |> String.split("\n", trim: true), into: %{} do
      [n, k] = String.split(line, "\t", parts: 2)
      {k, String.to_integer(n)}
    end

  new = for {k, n} <- counts, n > Map.get(old, k, 0), do: "#{n - Map.get(old, k, 0)} new  #{k}"

  if new == [] do
    IO.puts("sobelow ok (#{Enum.sum(Map.values(counts))} findings, none beyond #{base})")
  else
    IO.puts("sobelow gate FAIL: findings beyond #{base}:\n  " <> Enum.join(new, "\n  "))
    System.halt(1)
  end
end
