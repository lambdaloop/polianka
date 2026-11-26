defmodule Polianka.Capture.Prefilter do
  @moduledoc """
  Correction-capture stages −1, 0 and 1 (port of ext/src/capture/prefilter.ts; 03 §7.2, §7.3): a
  deterministic prefilter deciding which human messages are worth a classifier sub-call. Pure.
  """

  @threshold 0.25
  def threshold, do: @threshold

  # 03 §7.3 table (weights as specified; `decision` and env-alone are additions, D-IG19)
  @features [
    {"negation_imperative", 0.6, [~S"\b(don'?t|do not|never|stop|no need to|quit)\s+[a-z(]"]},
    {"always_never", 0.6, [~S"\b(always|never|ever)\b"]},
    {"contradiction", 0.55,
     [
       ~S"^(no|nope|wrong|incorrect)\b",
       ~S"\bi (said|told you|meant)\b",
       ~S"\bwe agreed\b",
       ~S"\bi thought we\b",
       ~S"\bnot\b.*\bbut\b",
       ~S"\binstead\b"
     ]},
    {"fact_marker", 0.45,
     [
       ~S"\b(is|are) (unreliable|broken|wrong|deprecated)\b",
       ~S"\bthere are \d+\b",
       ~S"\bshould be\b",
       ~S"\buse\b.*\b(instead|not)\b"
     ]},
    {"grant_marker", 0.5,
     [~S"\b(freely|without asking|no need to (ask|validate|check))\b", ~S"\bjust (submit|run|do) it\b"]},
    {"decision", 0.45,
     [
       ~S"\b(we'?ll|we will|let'?s) (go with|use|stick with|keep|switch to)\b",
       ~S"\b(from now on|going forward|by default)\b"
     ]},
    {"write_root", 0.45,
     [~S"\b(you can|you may|feel free to) (write|put|save)\b", ~S"\bput (the )?(outputs?|results?) (in|into|under)\b"]}
  ]
  @env ~S"\b(ssh|login\d+|bjobs|bsub|sbatch|squeue|pixi|conda|gpu|queue)\b|(^|\s)-q\s"
  @status ~S"^(status|check( on)?|how('?s| is) it going|any news|update\??|continue|go on|keep going|ok(ay)?|thanks|thank you)\b"
  @env_bonus 0.15
  @env_alone 0.3
  # all-caps words that are emphasis, not acronyms (EVER, NOT, NEVER, …); tech acronyms are ignored
  @acronyms MapSet.new(
              ~w(GPU CPU API CSV JSON URL PDF SSH LSF SLURM HPC RAM SSD NFS AWS GCS TSV PNG JPG MP4 README TODO FYI UTC EST PST LLM SDK CLI TUI MPJPE OOM NAN YAML TOML HTML HTTP HTTPS SQL VRAM CUDA ETA PR MIT)
            )

  def features, do: Enum.map(@features, fn {n, w, _} -> {n, w} end)

  # JS regexes are not multiline and `.` excludes newlines: the same as PCRE defaults
  defp rx(src), do: Regex.compile!(src)

  defp norm(s),
    do: s |> String.replace(["\u2018", "\u2019", "\u02BC"], "'") |> String.replace(["\u201C", "\u201D"], "\"")

  @doc "Stage 0 + stage 1 for one human message: `%{skip, p1, features, pass}`."
  def prefilter(text) do
    raw = (text || "") |> to_string() |> norm() |> String.trim()

    cond do
      raw == "" -> res("empty")
      String.starts_with?(raw, "/") -> res("command")
      String.length(raw) < 8 -> res("short")
      true -> score(raw)
    end
  end

  defp res(skip), do: %{skip: skip, p1: 0, features: [], pass: false}

  defp score(raw) do
    t = String.downcase(raw)

    {feats, p} =
      Enum.reduce(@features, {[], 0}, fn {name, w, res}, {fs, p} ->
        if Enum.any?(res, &Regex.match?(rx(&1), t)), do: {fs ++ [name], max(p, w)}, else: {fs, p}
      end)

    caps = ~r/\b[A-Z]{3,}\b/ |> Regex.scan(raw) |> List.flatten() |> Enum.reject(&MapSet.member?(@acronyms, &1))
    {feats, p} = if caps != [], do: {feats ++ ["all_caps"], max(p, 0.6)}, else: {feats, p}

    {feats, p} =
      if Regex.match?(rx(@env), t),
        do: {feats ++ ["env_marker"], if(p > 0, do: min(1, p + @env_bonus), else: @env_alone)},
        else: {feats, p}

    words = t |> String.split(~r/\s+/, trim: true) |> length()

    if Regex.match?(rx(@status), t) and words <= 6 and p == 0,
      do: %{skip: "status", p1: p, features: feats, pass: false},
      else: %{skip: nil, p1: Float.round(p * 1.0, 2), features: feats, pass: p >= @threshold}
  end

  @doc """
  Stages −1..1: should this input (`%{text, actor}`) get a classifier sub-call?
  `settings.correction_capture` must be true; only actor "human" is ever classified (03 §7.1).
  Returns `%{run, stage, reason, pre}` (stage "disabled" | "actor" | "skip" | "prefilter" | "classify").
  """
  def should_classify(inp, settings \\ %{}) do
    cond do
      settings[:correction_capture] != true ->
        %{run: false, stage: "disabled", reason: "correction_capture off", pre: nil}

      inp[:actor] != "human" ->
        %{run: false, stage: "actor", reason: "actor #{inp[:actor]}", pre: nil}

      true ->
        pre = prefilter(inp[:text])

        cond do
          pre.skip -> %{run: false, stage: "skip", reason: pre.skip, pre: pre}
          not pre.pass -> %{run: false, stage: "prefilter", reason: "p1 #{js_num(pre.p1)} < #{@threshold}", pre: pre}
          true -> %{run: true, stage: "classify", reason: Enum.join(pre.features, ","), pre: pre}
        end
    end
  end

  defp js_num(n) when is_float(n) and n == trunc(n), do: Integer.to_string(trunc(n))
  defp js_num(n), do: to_string(n)
end
