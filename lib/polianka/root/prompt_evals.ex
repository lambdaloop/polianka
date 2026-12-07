defmodule Polianka.Root.PromptEvals do
  @moduledoc """
  Eval cases for the c12 prompt rules (lane K). One JSON file per case in `test/prompts/evals/`:

      {
        "id": "k4_access_at_call",
        "rule": "K4",
        "incident": "motobs 12-02 access allowed but not applied",
        "modes": {"grant": "new"},
        "settings": {"access": ["read", "jobs"], "pace": "tending"},
        "prompt_has": ["applies at your next tool call"],
        "prompt_lacks": ["restarts"],
        "digest": "...", "tool_results": ["..."],
        "required": ["regex a good reply matches"], "forbidden": ["regex a good reply never matches"]
      }

  `prompt_has` and `prompt_lacks` are checked on the composed prompt (no model, in CI). `required` and
  `forbidden` are checked on a model's reply by `mix prompts.eval --cmd ...` (outside CI).
  """

  alias Polianka.Edge.Runtime.Prompts
  alias Polianka.Records.Kinds
  alias Polianka.Root.{PromptCompose, PromptRules}

  @rigour ~w(K7 K8 K9)
  @keys ~w(id rule modes required forbidden)

  @doc "Cases in `dir`, sorted by id."
  def load(dir) do
    dir
    |> Path.join("*.json")
    |> Path.wildcard()
    |> Enum.map(&(&1 |> File.read!() |> JSON.decode!() |> Map.put("file", &1)))
    |> Enum.sort_by(& &1["id"])
  end

  @doc "Problems with a case against `lib` (unknown rule, kind or mode, missing key, bad regex); `[]` when valid."
  def problems(c, lib) do
    rules = lib |> PromptRules.fragments() |> Map.values() |> Enum.map(&PromptRules.rule/1)

    missing = for k <- @keys, not Map.has_key?(c, k), do: "missing #{k}"
    rule = if c["rule"] in (rules ++ @rigour), do: [], else: ["unknown rule #{inspect(c["rule"])}"]

    kinds =
      for {k, m} <- c["modes"] || %{}, k not in Kinds.names() or m not in ~w(old shadow new), do: "bad mode #{k}=#{m}"

    regex =
      for r <- (c["required"] || []) ++ (c["forbidden"] || []),
          not match?({:ok, _}, Regex.compile(r)),
          do: "bad regex #{r}"

    missing ++ rule ++ kinds ++ regex
  end

  @doc """
  The prompt a case's session gets: the fixture child `sid` of `state` with the case's settings and jobs access,
  composed from `prompts_dir` with the case's modes.
  """
  def prompt(c, state, sid, prompts_dir) do
    settings = c["settings"] || %{}

    kids =
      Enum.map(state["children"], fn k ->
        if k["id"] == sid,
          do: Map.merge(k, %{"mode" => "research", "settings" => settings, "access" => %{"jobs" => true}}),
          else: k
      end)

    st = state |> Map.put("folder", false) |> Map.put("children", kids)
    opts = [prompts_dir: prompts_dir, read_task: fn _ -> nil end, record_modes: c["modes"] || %{}]
    {:ok, text, _} = Prompts.compose(st, sid, opts)
    text
  end

  @doc "`prompt_has` strings absent from `text` and `prompt_lacks` strings present in it."
  def prompt_misses(c, text) do
    has = for s <- c["prompt_has"] || [], not String.contains?(text, s), do: "lacks #{inspect(s)}"
    lacks = for s <- c["prompt_lacks"] || [], String.contains?(text, s), do: "has #{inspect(s)}"
    has ++ lacks
  end

  @doc "The turn input a model sees after the system prompt: the wake digest, then the tool results."
  def turn(c) do
    results = c["tool_results"] || []
    Enum.join([c["digest"] || "" | Enum.map(results, &("tool result:\n" <> &1))], "\n\n")
  end

  @doc "`required` patterns the reply misses and `forbidden` patterns it matches; `[]` is a pass."
  def grade(c, reply) do
    req = for r <- c["required"], not Regex.match?(Regex.compile!(r, "i"), reply), do: "missing /#{r}/"
    bad = for r <- c["forbidden"], Regex.match?(Regex.compile!(r, "i"), reply), do: "forbidden /#{r}/"
    req ++ bad
  end

  @doc "Library of `prompts_dir`, for `problems/2`."
  def library(prompts_dir), do: PromptCompose.load_library(shipped_dir: prompts_dir, repo: nil)
end
