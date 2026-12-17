defmodule Polianka.Capture.Classifier do
  @moduledoc """
  Correction-capture stage 2 (port of ext/src/capture/classifier.ts; 03 §6.4, §7.2): prompt builder for
  the classifier sub-call, output parser and the per-item decision rules. Pure.
  """
  alias Polianka.Subcall
  alias Polianka.Subcall.Untrusted

  @kinds ~w(fact policy agreement grant_suggestion write_root_suggestion none)
  @effects ~w(deny require_ask warn prefer allow)
  @classes ~w(command data_delete publish upload download compute_submit path_write other)
  @d12 ~w(data_delete publish upload)

  @template_path Path.join(__DIR__, "capture.md")
  @external_resource @template_path
  @template_raw File.read!(@template_path)

  @doc "The capture@v5 template body (frontmatter stripped), its job scheduler example filled (`Polianka.Scheduler`)."
  def template, do: Regex.replace(~r/\A---\n.*?\n---\n/s, @template_raw, "") |> Polianka.Scheduler.sub()
  def kinds, do: @kinds

  @doc """
  Build `%{system, user, prompt_hash}`. `inp`: `:message`, `:context` (last agent message or nil),
  `:entries` (`%{id, text, human}`), `:max_entries` (80).
  """
  def build_prompt(template, inp) do
    case :binary.matches(template, "\nCURRENT ENTRIES") do
      [] ->
        raise ArgumentError, "capture template lacks a CURRENT ENTRIES section"

      ms ->
        {pos, _} = List.last(ms)
        cut = pos + 1
        head = binary_part(template, 0, cut)
        tail = binary_part(template, cut, byte_size(template) - cut)

        system =
          String.trim_trailing(head) <>
            "\n\n" <> Untrusted.rule() <> " Lili's MESSAGE is not wrapped and is the only text to classify."

        entries = entries_block(inp)
        context = context_block(inp)

        # one pass: text substituted for one placeholder is never scanned for the others
        vals = %{"entries" => entries, "context" => context, "message" => String.trim(inp[:message] || "")}

        user =
          ~r/\{\{\s*(entries|context|message)\s*\}\}/
          |> Regex.replace(tail, fn _, name -> Map.fetch!(vals, name) end)
          |> String.trim_trailing()

        %{
          system: system,
          user: user,
          prompt_hash: "sha256:" <> Base.encode16(:crypto.hash(:sha256, template), case: :lower)
        }
    end
  end

  # Lili's entries first (marked ★), then the agents' entries wrapped as untrusted
  defp entries_block(inp) do
    ents = Enum.take(inp[:entries] || [], inp[:max_entries] || 80)
    human = for e <- ents, e[:human], do: "#{e.id}★: #{one_line(e.text)}"
    agent = for e <- ents, !e[:human], do: "#{e.id}: #{one_line(e.text)}"

    [
      Enum.join(human, "\n") |> nonempty("(none from Lili)"),
      if(agent != [],
        do: Untrusted.wrap(Enum.join(agent, "\n"), source: "ledger", note: "entries written by agents", max: 8000),
        else: ""
      )
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp context_block(inp) do
    if inp[:context] not in [nil, ""],
      do: Untrusted.wrap(inp[:context], source: "agent", note: "last agent message", max: 2000),
      else: "(none)"
  end

  defp nonempty("", d), do: d
  defp nonempty(s, _), do: s

  defp one_line(s),
    do: (s || "") |> to_string() |> String.replace(~r/\s+/u, " ") |> String.trim() |> String.slice(0, 300)

  @secret ~r/\b(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|hf_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|xox[abp]-[A-Za-z0-9-]{10,}|[A-Za-z0-9_\-]{32,})\b/

  @doc "03 §11: secrets → `<redacted>`. `{text, changed?}`."
  def redact_secrets(s) do
    out = Regex.replace(@secret, s, "<redacted>")
    {out, out != s}
  end

  @doc "Parse and validate the classifier answer: `%{items, errors}`; never raises."
  def parse_output(text, opts \\ []) do
    case Subcall.extract_json(text) do
      {:error, msg} ->
        %{items: [], errors: ["unparseable: #{msg}"]}

      {:ok, obj} ->
        ids = MapSet.new(opts[:entry_ids] || [])

        {raw, errs} =
          case obj do
            %{"items" => l} when is_list(l) -> {l, []}
            l when is_list(l) -> {l, ["missing items[]"]}
            _ -> {[], ["missing items[]"]}
          end

        {items, errs} =
          raw
          |> Enum.with_index()
          |> Enum.reduce({[], errs}, fn {it, i}, {acc, es} ->
            case item(it, i, ids) do
              {:ok, x, e2} -> {[x | acc], es ++ e2}
              {:drop, e2} -> {acc, es ++ e2}
            end
          end)

        %{items: Enum.reverse(items), errors: errs}
    end
  end

  defp str(nil), do: ""
  defp str(s) when is_binary(s), do: s
  defp str(x), do: to_string(x)

  defp item(it, i, _ids) when not is_map(it), do: {:drop, ["item #{i}: not an object"]}

  defp item(it, i, ids) do
    kind = if it["kind"] in @kinds, do: it["kind"]

    if !kind do
      {:drop, ["item #{i}: bad kind #{JSON.encode!(it["kind"])}"]}
    else
      build_item(it, i, ids, kind)
    end
  end

  defp build_item(it, i, ids, kind) do
    {conf, es} =
      case num(it["confidence"]) do
        nil -> {0, ["item #{i}: bad confidence"]}
        n -> {n |> max(0) |> min(1), []}
      end

    {t1, c1} = redact_secrets(it["text"] |> str() |> String.trim() |> String.slice(0, 300))
    {t2, c2} = redact_secrets(it["verbatim"] |> str() |> String.trim() |> String.slice(0, 600))
    {dup, es} = known_duplicate(it["duplicate_of"], i, ids, es)
    {policy, es} = policy(it["policy"], i, es)

    if kind == "policy" and policy == nil do
      {:drop, es ++ ["item #{i}: policy item without a valid policy"]}
    else
      x = %{
        kind: kind,
        text: t1,
        verbatim: t2,
        policy: policy,
        scope: if(it["scope"] == "session", do: "session", else: "topic"),
        duplicate_of: dup,
        confidence: conf
      }

      x = if c1 or c2, do: Map.put(x, :redacted, true), else: x
      x = if kind == "write_root_suggestion", do: Map.put(x, :paths, suggested_paths(it, policy)), else: x

      if kind != "none" and t1 == "", do: {:drop, es ++ ["item #{i}: empty text"]}, else: {:ok, x, es}
    end
  end

  # a duplicate_of that names neither a current entry nor a builtin is dropped with an error
  defp known_duplicate(d, i, ids, es) do
    dup = if is_binary(d) and d not in ["", "null"], do: d

    if dup && !String.starts_with?(dup, "builtin:") && !MapSet.member?(ids, dup),
      do: {nil, es ++ ["item #{i}: duplicate_of #{dup} is not a current entry"]},
      else: {dup, es}
  end

  defp suggested_paths(it, policy) do
    found = Regex.scan(~r/(?:~|\/)[^\s"'`,;]+/, str(it["text"])) |> List.flatten()
    ps = [policy && policy.path_glob | found] |> Enum.filter(&(&1 not in [nil, ""]))
    ps |> Enum.map(&Regex.replace(~r/\/\*\*?$/, &1, "")) |> Enum.uniq()
  end

  defp policy(p, i, es) when is_map(p) do
    effect = if p["effect"] in @effects, do: p["effect"]
    cls = if p["class"] in @classes, do: p["class"], else: "command"

    cmd =
      case p["cmd_regex"] do
        s when is_binary(s) and s != "" -> s
        _ -> nil
      end

    {cmd, es} =
      if cmd && match?({:error, _}, Regex.compile(cmd)),
        do: {nil, es ++ ["item #{i}: invalid cmd_regex"]},
        else: {cmd, es}

    s_or_nil = fn v -> if is_binary(v) and v != "", do: v end

    if effect,
      do:
        {%{
           effect: effect,
           sticky: p["sticky"] not in [nil, false, 0, ""],
           class: cls,
           cmd_regex: cmd,
           path_glob: s_or_nil.(p["path_glob"]),
           expires: s_or_nil.(p["expires"])
         }, es},
      else: {nil, es ++ ["item #{i}: bad policy.effect"]}
  end

  defp policy(_, _i, es), do: {nil, es}

  defp num(n) when is_number(n), do: n
  defp num(true), do: 1
  defp num(false), do: 0
  defp num(nil), do: 0

  defp num(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> f
      _ -> if String.trim(s) == "", do: 0, else: nil
    end
  end

  defp num(_), do: nil

  @doc "03 §7.2 per-item rules: `[%{item, action, reason, enforce?}]`."
  def decide(items), do: Enum.map(items, &decide_item/1)

  defp decide_item(it) do
    c = it.confidence

    cond do
      it.kind == "none" ->
        %{item: it, action: :log, reason: none_reason(it)}

      it.kind == "grant_suggestion" or (it.policy && it.policy.effect == "allow" && it.policy.class in @d12) ->
        %{item: it, action: if(c >= 0.5, do: :grant_fyi, else: :log), reason: "grants are created only by Lili"}

      it.kind == "write_root_suggestion" ->
        %{
          item: it,
          action: if(c >= 0.5, do: :write_root_fyi, else: :log),
          reason: "write roots are created only by Lili"
        }

      c < 0.5 ->
        %{item: it, action: :log, reason: "confidence #{c} < 0.5"}

      it.duplicate_of ->
        %{item: it, action: :reaffirm, reason: "restates #{it.duplicate_of}"}

      c < 0.75 or it[:redacted] ->
        %{
          item: it,
          action: :propose,
          reason: if(it[:redacted], do: "contained a secret (redacted)", else: "confidence #{c} < 0.75")
        }

      true ->
        append_decision(it, c)
    end
  end

  defp none_reason(it) do
    if it.duplicate_of && String.starts_with?(it.duplicate_of, "builtin:"),
      do: "restates #{it.duplicate_of}",
      else: "kind none"
  end

  defp append_decision(it, c) do
    d = %{item: it, action: :append, reason: "confidence #{c} ≥ 0.75"}

    if it.kind == "policy" and it.policy.effect == "deny",
      do: Map.put(d, :enforce, if(c >= 0.9, do: "code", else: "prompt")),
      else: d
  end

  @doc "Ledger entry draft (string keys) for a decision; the caller fills id/ts/by/source/why/status."
  def entry_draft(d, msg \\ %{}) do
    it = d.item
    fields = %{"verbatim" => if(it.verbatim == "", do: nil, else: it.verbatim)}

    fields =
      if p = it.policy do
        Map.merge(fields, %{
          "effect" => p.effect,
          "sticky" => p.sticky,
          "expires_at" => p.expires,
          "match" => %{"class" => p.class, "cmd_regex" => p.cmd_regex, "path_glob" => p.path_glob},
          "enforce" => d[:enforce] || if(p.effect == "prefer", do: "prompt", else: "code")
        })
      else
        fields
      end

    %{
      "type" => it.kind,
      "text" => it.text,
      "scope" => if(it.scope == "session" and msg[:node], do: %{"nodes" => [msg[:node]]}),
      "pinned" => true,
      "human_owned" => true,
      "fields" => fields,
      "capture" => %{
        "confidence" => it.confidence,
        "msg_ref" => msg[:msg_ref],
        "via" => msg[:via],
        "prompt_hash" => msg[:prompt_hash]
      }
    }
  end
end
