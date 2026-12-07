defmodule Polianka.Root.PromptFile do
  @moduledoc "Prompt files (port of ext/src/prompts/files.ts): front matter, normalization, hashing, template rendering. Pure."
  alias Polianka.Root.PromptError

  @enforce_keys [:id, :body, :sha256]
  defstruct [:id, :version, :body, :sha256, :src, :path, applies_to: %{}, vars: [], meta: %{}]

  @type t :: %__MODULE__{
          id: String.t(),
          version: term(),
          body: String.t(),
          sha256: String.t(),
          src: term(),
          path: Path.t() | nil,
          applies_to: map(),
          vars: [String.t()],
          meta: map()
        }

  @allowed_vars MapSet.new(~w(
    topic_name topic_title session_name parent_name depth max_depth mode settings role
    repo dev session_dir cwd topic_dir commit_policy access run_name run_dir
    model thinking models identity_line plan_fyi_jobs plan_fyi_lines plan_fyi_hours plan_fyi_spawns
    entries context message
    topic presence autonomy llm_ranking kinds card tz))
  @legacy_folder_vars MapSet.new(["project"])
  @var_re ~r/\{\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}\}/

  def allowed_vars, do: @allowed_vars

  @doc "LF endings, per-line trailing whitespace stripped, trailing blank lines removed, one final newline."
  def normalize_text(s) do
    s
    |> strip_bom()
    |> crlf()
    |> String.split("\n")
    |> Enum.map_join("\n", &Regex.replace(~r/[ \t]+$/, &1, ""))
    |> String.replace(~r/\n+$/, "")
    |> Kernel.<>("\n")
  end

  def sha256hex(s), do: :crypto.hash(:sha256, s) |> Base.encode16(case: :lower)

  def vars_of(body), do: Regex.scan(@var_re, body, capture: :all_but_first) |> Enum.map(&hd/1) |> Enum.uniq()

  @doc "Parse one prompt file; `id` = path without .md. Raises PromptError."
  def parse!(text, id, src, path \\ nil) do
    t = text |> strip_bom() |> crlf() |> then(&Regex.replace(~r/[ \t]+$/m, &1, ""))
    {meta, body} = split_front_matter!(t, id, src)

    if Map.has_key?(meta, "id") and meta["id"] != id,
      do: raise(PromptError.new("bad_front_matter", ~s|#{id}: front matter id "#{meta["id"]}" must equal its path|))

    version = if is_integer(meta["version"]), do: meta["version"], else: nil

    if src == "shipped" and version == nil,
      do: raise(PromptError.new("bad_front_matter", "#{id}: shipped prompt files need an integer version"))

    norm = normalize_text(body)
    vars = vars_of(norm)
    check_vars!(vars, id, src)
    applies = if is_map(meta["applies_to"]), do: meta["applies_to"], else: %{}

    %__MODULE__{
      id: id,
      version: version,
      applies_to: applies,
      body: norm,
      sha256: sha256hex(norm),
      src: src,
      path: path,
      vars: vars,
      meta: meta
    }
  end

  defp split_front_matter!(t, id, src) do
    if String.starts_with?(t, "---\n") do
      case index_of(t, "\n---", 4) do
        nil ->
          raise PromptError.new("bad_front_matter", "#{id}: unterminated front matter")

        e ->
          meta = parse_front_matter(binary_part(t, 4, e - 4))

          body =
            case index_of(t, "\n", e + 1) do
              nil -> t
              nl -> binary_part(t, nl + 1, byte_size(t) - nl - 1)
            end

          {meta, body}
      end
    else
      if src == "shipped",
        do: raise(PromptError.new("bad_front_matter", "#{id}: shipped prompt files need front matter"))

      {%{}, t}
    end
  end

  defp check_vars!(vars, id, src) do
    bad =
      Enum.reject(
        vars,
        &(MapSet.member?(@allowed_vars, &1) or rule_var?(&1) or
            (src == "folder" and MapSet.member?(@legacy_folder_vars, &1)))
      )

    if bad != [],
      do:
        raise(
          PromptError.new(
            "unknown_var",
            "#{id}: unknown template variable(s) #{Enum.map_join(bad, ", ", &"{{#{&1}}}")}"
          )
        )
  end

  @doc "A record-mode rule fragment variable, `{{rule_<name>}}` (see `Polianka.Root.PromptRules`)."
  def rule_var?(v), do: Regex.match?(~r/^rule_[a-z][a-z0-9_]*$/, v)

  @doc "Render `{{var}}`; a used variable with no value raises `missing_var`. `vars` keys are strings."
  def render!(body, vars, id \\ "?") do
    Regex.replace(@var_re, body, fn _, k ->
      case Map.get(vars, k) do
        nil -> raise PromptError.new("missing_var", "#{id}: no value for {{#{k}}}")
        v when is_binary(v) -> v
        v -> to_string(v)
      end
    end)
  end

  defp parse_front_matter(src) do
    src
    |> String.split("\n")
    |> Enum.reduce(%{}, fn raw, acc ->
      line = Regex.replace(~r/\s+#.*$/, raw, "", global: false) |> String.trim_trailing()

      if String.trim(line) == "" do
        acc
      else
        case Regex.run(~r/^([A-Za-z_][\w-]*)\s*:\s*(.*)$/, line) do
          [_, k, v] -> Map.put(acc, k, scalar(v))
          _ -> raise PromptError.new("bad_front_matter", "cannot parse front matter line: #{raw}")
        end
      end
    end)
  end

  defp scalar(v) do
    v = String.trim(v)

    cond do
      String.starts_with?(v, "{") and String.ends_with?(v, "}") and byte_size(v) >= 2 ->
        v
        |> binary_part(1, byte_size(v) - 2)
        |> String.split(",")
        |> Enum.reject(&(String.trim(&1) == ""))
        |> Map.new(fn part ->
          case :binary.match(part, ":") do
            :nomatch ->
              raise PromptError.new("bad_front_matter", "bad map entry: #{part}")

            {i, _} ->
              {String.trim(binary_part(part, 0, i)),
               to_string(scalar(binary_part(part, i + 1, byte_size(part) - i - 1)))}
          end
        end)

      Regex.match?(~r/^-?\d+$/, v) ->
        String.to_integer(v)

      Regex.match?(~r/^(['"]).*\1$/, v) ->
        binary_part(v, 1, byte_size(v) - 2)

      true ->
        v
    end
  end

  defp strip_bom("\uFEFF" <> s), do: s
  defp strip_bom(s), do: s
  defp crlf(s), do: Regex.replace(~r/\r\n?/, s, "\n")

  defp index_of(s, pat, from) when from <= byte_size(s) do
    case :binary.match(s, pat, scope: {from, byte_size(s) - from}) do
      {i, _} -> i
      :nomatch -> nil
    end
  end

  defp index_of(_, _, _), do: nil
end
