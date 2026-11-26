defmodule Polianka.Tools.Files.SpecText do
  @moduledoc """
  Spec text: normalising, parsing and hashing a spec, and the file-glob algebra used for its Files and interfaces section.
  """

  @sections ["Changes", "Files and interfaces", "Acceptance tests", "Out of scope"]

  # ---------------------------------------------------------- spec text

  @doc "Normalize for hashing: LF, trailing whitespace stripped per line and at the end."
  def normalize_spec(text) do
    text
    |> String.replace(~r/\r\n?/, "\n")
    |> String.split("\n")
    |> Enum.map_join("\n", &String.replace(&1, ~r/[ \t]+$/, ""))
    |> String.replace(~r/\n+$/, "")
    |> Kernel.<>("\n")
  end

  def spec_sha(text), do: :crypto.hash(:sha256, normalize_spec(text)) |> Base.encode16(case: :lower)

  defp parse_scalar(v) do
    s = String.trim(v)

    cond do
      s in ["", "null", "~"] ->
        nil

      s in ["true", "false"] ->
        s == "true"

      Regex.match?(~r/^-?\d+(\.\d+)?$/, s) ->
        if String.contains?(s, "."), do: String.to_float(s), else: String.to_integer(s)

      String.starts_with?(s, "{") and String.ends_with?(s, "}") ->
        s
        |> String.slice(1..-2//1)
        |> String.split(",")
        |> Enum.reduce(%{}, fn kv, acc ->
          case :binary.match(kv, ":") do
            {i, _} when i > 0 ->
              Map.put(
                acc,
                String.trim(binary_part(kv, 0, i)),
                parse_scalar(binary_part(kv, i + 1, byte_size(kv) - i - 1))
              )

            _ ->
              acc
          end
        end)

      String.starts_with?(s, "[") and String.ends_with?(s, "]") ->
        s |> String.slice(1..-2//1) |> String.split(",") |> Enum.map(&parse_scalar/1) |> Enum.reject(&is_nil/1)

      true ->
        String.replace(s, ~r/^["']|["']$/, "")
    end
  end

  defp file_of_bullet(item) do
    {tok, bt} =
      case Regex.run(~r/`([^`]+)`/, item) do
        [_, t] -> {t, true}
        _ -> {item |> String.trim() |> String.split(~r/\s+/) |> List.first() |> Kernel.||(""), false}
      end

    tok =
      if bt,
        do: tok,
        else: tok |> String.replace(~r/[:,;]$/, "") |> String.replace(~r/^\*\*(?=[^*])|(?<=[^*\/])\*\*$/, "")

    cond do
      tok == "" or Regex.match?(~r/\s/, tok) -> nil
      not Regex.match?(~r/[\/.*~]/, tok) -> nil
      true -> String.replace(tok, ~r/^\.\//, "")
    end
  end

  @doc "TS parseSpec: front matter, title, sections, gate_files, acceptance, errors."
  def parse_spec(text) do
    {front, body} = split_front(normalize_spec(text))
    {sections, order, title} = split_sections(body, if(is_binary(front["title"]), do: front["title"], else: nil))
    find = fn name -> Enum.find(order, &(String.downcase(&1) == String.downcase(name))) end
    bullets = fn sec -> bullets_of(sections, sec) end

    gate_files =
      bullets.(find.("Files and interfaces")) |> Enum.map(&file_of_bullet/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    acceptance = bullets.(find.("Acceptance tests"))
    errors = section_errors(sections, find) ++ list_errors(find, gate_files, acceptance)

    %{
      front: front,
      title: title,
      sections: sections,
      order: order,
      gate_files: gate_files,
      acceptance: acceptance,
      errors: errors
    }
  end

  defp split_front(norm) do
    case Regex.run(~r/^---\n([\s\S]*?)\n---\n/, norm) do
      [all, fm] -> {front_map(fm), binary_part(norm, byte_size(all), byte_size(norm) - byte_size(all))}
      _ -> {%{}, norm}
    end
  end

  defp front_map(fm) do
    fm
    |> String.split("\n")
    |> Enum.reduce(%{}, fn line, acc ->
      case Regex.run(~r/^([A-Za-z_][\w-]*):\s*(.*)$/, line) do
        [_, k, v] -> Map.put(acc, k, parse_scalar(v))
        _ -> acc
      end
    end)
  end

  defp split_sections(body, title0) do
    {sections, order, title, _cur, _fence} =
      body |> String.split("\n") |> Enum.reduce({%{}, [], title0, nil, false}, &section_line/2)

    {sections, order, title}
  end

  defp section_line(line, {secs, ord, title, cur, fence}) do
    fence = if String.starts_with?(line, "```"), do: not fence, else: fence
    {title, h2} = if fence, do: {title, nil}, else: {title_of(line, title), h2_of(line)}

    cond do
      h2 -> {Map.put(secs, h2, ""), if(h2 in ord, do: ord, else: ord ++ [h2]), title, h2, fence}
      cur -> {Map.update!(secs, cur, &(&1 <> line <> "\n")), ord, title, cur, fence}
      true -> {secs, ord, title, cur, fence}
    end
  end

  defp title_of(line, title) do
    case Regex.run(~r/^# (.+)$/, line) do
      [_, t] when is_nil(title) -> String.trim(t)
      _ -> title
    end
  end

  defp h2_of(line) do
    case Regex.run(~r/^## (.+?)\s*$/, line) do
      [_, h] -> String.trim(h)
      _ -> nil
    end
  end

  defp section_errors(sections, find) do
    Enum.flat_map(@sections, fn s ->
      k = find.(s)

      cond do
        is_nil(k) or String.trim(sections[k]) == "" ->
          ["missing section \"## #{s}\" (or it is empty)"]

        Regex.match?(~r/^\s*[-*]\s*…\s*$/u, String.trim(sections[k])) or
            String.contains?(sections[k], "path/to/file.py") ->
          ["\"## #{s}\" still has the skeleton placeholder"]

        true ->
          []
      end
    end)
  end

  defp bullets_of(_sections, nil), do: []

  defp bullets_of(sections, sec) do
    sections[sec]
    |> String.split("\n")
    |> Enum.flat_map(fn l ->
      case Regex.run(~r/^\s*(?:[-*+]|\d+[.)])\s+(.*)$/, l) do
        [_, x] when x != "" -> [x]
        _ -> []
      end
    end)
  end

  defp list_errors(find, gate_files, acceptance) do
    if(find.("Files and interfaces") && gate_files == [],
      do: ["\"## Files and interfaces\" lists no paths (one bullet per file or glob, e.g. \"- `src/x.py` — new CLI\")"],
      else: []
    ) ++
      if(find.("Acceptance tests") && acceptance == [],
        do: ["\"## Acceptance tests\" needs at least one runnable item (a bullet)"],
        else: []
      )
  end

  @doc false
  def section(p, name), do: (k = Enum.find(p.order, &(String.downcase(&1) == String.downcase(name)))) && p.sections[k]

  def spec_skeleton(title, suggestion \\ nil) do
    "---\ntitle: #{title}\n#{if suggestion, do: "suggestion: #{suggestion}\n", else: ""}# diff_budget: {lines: 800, files: 20}\n# commit_policy: current_branch\n---\n# #{title}\n\n## Changes\n- …\n\n## Files and interfaces\n- `path/to/file.py` — what changes there\n\n## Acceptance tests\n- `pixi run pytest tests/test_x.py` passes\n\n## Out of scope\n- …\n"
  end

  @doc false
  def slugify(s) do
    s
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.replace(~r/^-+|-+$/, "")
    |> String.slice(0, 48)
    |> then(&if(&1 == "", do: "spec", else: &1))
  end

  # glob matching (guards/zones.ts globMatch: ** any depth, * within a segment, ? one char)
  def glob_match(p, g) do
    re =
      g
      |> Regex.escape()
      |> String.replace("\\*\\*/", "(?:.*/)?")
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")
      |> String.replace("\\?", "[^/]")

    Regex.match?(~r/^#{re}$/, p)
  end

  @doc false
  def wild?(p), do: Regex.match?(~r/[*?\[{]/, p)

  def glob_covers(g, o) do
    cond do
      g == o ->
        true

      not wild?(o) ->
        glob_match(o, g)

      true ->
        gp = String.replace(g, ~r/\/\*\*$/, "")
        String.ends_with?(g, "/**") and (o == gp or String.starts_with?(o, gp <> "/"))
    end
  end

  def globs_overlap(a, b) do
    if a == b or glob_covers(a, b) or glob_covers(b, a) do
      true
    else
      lit = fn p -> p |> String.split(~r/[*?\[{]/) |> hd() end
      la = lit.(a)
      lb = lit.(b)
      wild?(a) and wild?(b) and (String.starts_with?(la, lb) or String.starts_with?(lb, la))
    end
  end

  def line_delta(a, b) do
    norm = fn t ->
      normalize_spec(t)
      |> String.split("\n")
      |> Enum.map(&String.trim_trailing/1)
      |> Enum.filter(&(String.trim(&1) != ""))
    end

    aa = norm.(a)
    bb = norm.(b)
    {take(bb, Enum.frequencies(aa)), take(aa, Enum.frequencies(bb))}
  end

  defp take(xs, other) do
    {out, _} =
      Enum.reduce(xs, {[], other}, fn x, {acc, o} ->
        n = Map.get(o, x, 0)
        if n > 0, do: {acc, Map.put(o, x, n - 1)}, else: {[x | acc], o}
      end)

    Enum.reverse(out)
  end

  def widened_files(prev, next), do: Enum.reject(next, fn f -> Enum.any?(prev, &(&1 == f or glob_covers(&1, f))) end)
end
