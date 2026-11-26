defmodule Polianka.Actions.Decl do
  @moduledoc """
  Actions (D71), port of `ext/src/actions/index.ts`: parsing and validating the `actions`
  block of the topic repo's `.pi/hub.json`, argument validation, argv building, mode and
  grant checks, summaries and the declaration hash. Pure. No shell is ever involved: a
  command is a whitespace-split argv template and every `{arg}` placeholder becomes one
  validated argv word.

  Args keep their declared order: `decl.args` is a list of `{name, spec}`.
  """

  defmodule Obj do
    @moduledoc false
    # a JSON object with its key order kept (declaration order matters for args and listings)
    defstruct values: []

    @type t :: %__MODULE__{values: [{String.t(), term()}]}
  end

  @modes ~w(build research ops studio manager)
  @approve ~w(ask grant auto)
  @top_keys ~w(run args health health_retries health_interval_s health_timeout_s previous rollback approve
                modes timeout_s cwd summary description restart_hosts restart_root)
  @arg_keys ~w(default enum pattern type min max allow_dash description)
  @name_re ~r/^[a-z][a-z0-9_-]{0,31}$/
  @argname_re ~r/^[A-Za-z_][A-Za-z0-9_]{0,31}$/
  @ph_re ~r/\{([^{}]*)\}/
  @ref_re ~r/^[A-Za-z0-9._\/-]+$/
  @ctl_re ~r/[\x{0000}-\x{001f}\x{007f}]/u
  @max_arg_len 200

  @grant_class "topic_action"

  def modes, do: @modes
  def ref_re, do: @ref_re
  def grant_class, do: @grant_class
  def action_grant_class?(c), do: c in [@grant_class, "project_action"]

  # ------------------------------------------------------------------ reading

  @doc "Read the `actions` block of a hub.json file (fresh every call)."
  def read_file(file) do
    case File.read(file) do
      {:ok, text} ->
        case block_of(text) do
          {:ok, block} -> parse_actions(block)
          {:error, e} -> %{actions: %{}, invalid: %{}, error: e}
        end

      _ ->
        %{actions: %{}, invalid: %{}, error: nil}
    end
  end

  @doc "The `actions` value of hub.json text (nil when absent)."
  def block_of(text) do
    case decode_ordered(text) do
      {:ok, %__MODULE__.Obj{} = j} -> {:ok, ordered_get(j, "actions")}
      {:ok, _} -> {:error, "hub.json must be a JSON object"}
      {:error, e} -> {:error, "hub.json is not valid JSON: #{e}"}
    end
  end

  defp decode_ordered(text) do
    dec = %{object_finish: fn acc, old -> {%__MODULE__.Obj{values: Enum.reverse(acc)}, old} end}

    case :json.decode(String.trim(text), :ok, dec) do
      {v, :ok, ""} -> {:ok, v}
      {_, _, rest} -> {:error, "trailing data #{inspect(binary_part(rest, 0, min(20, byte_size(rest))))}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    _, e -> {:error, inspect(e)}
  end

  defp ordered_get(%__MODULE__.Obj{values: vs}, k), do: Enum.find_value(vs, fn {kk, v} -> if kk == k, do: v end)

  defp pairs(%__MODULE__.Obj{values: vs}), do: vs
  defp pairs(m) when is_map(m), do: m |> Map.to_list() |> Enum.sort()
  defp obj?(%__MODULE__.Obj{}), do: true
  defp obj?(m), do: is_map(m)

  @doc "Plain (unordered) map of an ordered JSON object, recursively."
  def plain(%__MODULE__.Obj{values: vs}), do: Map.new(vs, fn {k, v} -> {k, plain(v)} end)
  def plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  def plain(m) when is_map(m), do: Map.new(m, fn {k, v} -> {k, plain(v)} end)
  def plain(v), do: v

  def parse_actions(nil), do: %{actions: %{}, invalid: %{}, error: nil}

  def parse_actions(block) do
    if obj?(block) do
      Enum.reduce(pairs(block), %{actions: %{}, invalid: %{}, error: nil}, fn {name, raw}, acc ->
        case parse_action(name, raw) do
          {:ok, d} -> put_in(acc, [:actions, name], d)
          {:error, m} -> put_in(acc, [:invalid, name], m)
        end
      end)
    else
      %{actions: %{}, invalid: %{}, error: "actions must be an object of name → declaration"}
    end
  end

  # ------------------------------------------------------------------ one declaration

  def parse_action(name, raw) do
    try do
      {:ok, parse_action!(name, raw)}
    catch
      {:bad, m} -> {:error, m}
    end
  end

  defp bad(m), do: throw({:bad, m})

  defp parse_action!(name, raw) do
    unless is_binary(name) and Regex.match?(@name_re, name), do: bad("name: lowercase letters, digits, - and _ (≤ 32)")
    unless obj?(raw), do: bad("an object")
    r = pairs(raw)
    rm = Map.new(r)
    for {k, _} <- r, k not in @top_keys, do: bad(~s(unknown key "#{k}"))

    args = parse_args!(rm)
    names = Enum.map(args, &elem(&1, 0))
    {run, health, previous, rollback} = parse_templates!(rm, names)
    approve = Map.get(rm, "approve") || "ask"
    unless approve in @approve, do: bad("approve: ask | grant | auto")
    modes = parse_modes!(rm)
    cwd = parse_cwd!(rm)
    restart_hosts = parse_restart_hosts!(rm)
    summary = parse_summary!(rm, names)

    Map.merge(
      %{
        name: name,
        run: run,
        args: args,
        health: health,
        previous: previous,
        rollback: rollback,
        approve: approve,
        restart_hosts: restart_hosts,
        restart_root: rm["restart_root"] == true,
        modes: Enum.uniq(modes),
        cwd: cwd,
        summary: summary
      },
      limits(rm)
    )
  end

  defp parse_templates!(rm, names) do
    unless Map.has_key?(rm, "run"), do: bad("run: required")
    run = template!("run", rm["run"], names, [])
    health = if Map.has_key?(rm, "health"), do: template!("health", rm["health"], names, [])
    previous = if Map.has_key?(rm, "previous"), do: template!("previous", rm["previous"], names, [])

    rollback =
      if Map.has_key?(rm, "rollback"),
        do: template!("rollback", rm["rollback"], names, if(previous, do: ["previous_ref"], else: []))

    {run, health, previous, rollback}
  end

  defp parse_restart_hosts!(rm) do
    restart_hosts = Map.get(rm, "restart_hosts") || "none"
    unless restart_hosts in ~w(none jcode pi all), do: bad("restart_hosts: none | jcode | pi | all")
    if Map.has_key?(rm, "restart_root") and not is_boolean(rm["restart_root"]), do: bad("restart_root: true | false")
    restart_hosts
  end

  defp parse_args!(rm) do
    case Map.fetch(rm, "args") do
      :error ->
        []

      {:ok, a} ->
        unless obj?(a), do: bad("args: an object of name → spec")

        for {an, as} <- pairs(a) do
          if not Regex.match?(@argname_re, an) or an == "previous_ref", do: bad("args.#{an}: not a valid argument name")
          {an, parse_arg_spec!(an, as)}
        end
    end
  end

  defp parse_modes!(rm) do
    modes = if Map.has_key?(rm, "modes"), do: rm["modes"], else: ["build"]

    if not is_list(modes) or modes == [] or Enum.any?(modes, &(&1 not in @modes)),
      do: bad("modes: a non-empty list of #{Enum.join(@modes, " | ")}")

    modes
  end

  defp parse_cwd!(rm) do
    case Map.fetch(rm, "cwd") do
      :error ->
        "."

      {:ok, c} ->
        if not is_binary(c) or c == "" or String.starts_with?(c, "/") or ".." in String.split(c, "/"),
          do: bad("cwd: a path relative to the root folder (no ..)")

        case String.replace(c, ~r/\/+$/, "") do
          "" -> "."
          x -> x
        end
    end
  end

  defp parse_summary!(rm, names) do
    case Map.fetch(rm, "summary") do
      :error ->
        nil

      {:ok, s} ->
        if not is_binary(s) or String.trim(s) == "" or String.length(s) > 100 or String.contains?(s, "\n"),
          do: bad("summary: one line (≤ 100 chars)")

        s = String.trim(s)
        for [_, n] <- Regex.scan(@ph_re, s), n not in names, do: bad("summary: unknown placeholder {#{n}}")
        s
    end
  end

  defp limits(rm) do
    %{
      health_retries: pos_int(rm["health_retries"], "health_retries", 0, 60, 10),
      health_interval_s: pos_int(rm["health_interval_s"], "health_interval_s", 0, 30, 1),
      health_timeout_s: pos_int(rm["health_timeout_s"], "health_timeout_s", 1, 120, 5),
      timeout_s: pos_int(rm["timeout_s"], "timeout_s", 1, 3600, 600),
      description: if(is_binary(rm["description"]), do: String.slice(rm["description"], 0, 160))
    }
  end

  defp pos_int(nil, _, _, _, d), do: d
  defp pos_int(v, _l, min, max, _) when is_integer(v) and v >= min and v <= max, do: v
  defp pos_int(_, l, min, max, _), do: bad("#{l}: an integer from #{min} to #{max}")

  @doc "Whitespace-split argv template; no quoting, no shell syntax."
  def tokenize(t) when is_binary(t) do
    case String.split(t) do
      [] ->
        {:error, "is empty"}

      toks ->
        Enum.find_value(toks, {:ok, toks}, fn tok ->
          cond do
            Regex.match?(~r/['"`\\]/, tok) ->
              {:error,
               "#{JSON.encode!(tok)}: quotes and backslashes are not supported (no shell: one token is one argument)"}

            Regex.match?(@ctl_re, tok) ->
              {:error, "control characters"}

            true ->
              nil
          end
        end)
    end
  end

  def tokenize(_), do: {:error, "must be a string"}

  defp template!(label, t, names, extra) do
    toks =
      case tokenize(t) do
        {:ok, toks} -> toks
        {:error, m} -> bad("#{label} #{m}")
      end

    toks
    |> Enum.with_index()
    |> Enum.each(fn {tok, i} ->
      ph = for [_, n] <- Regex.scan(@ph_re, tok), do: n

      if Regex.match?(~r/[{}]/, Regex.replace(@ph_re, tok, "")),
        do: bad("#{label}: #{JSON.encode!(tok)}: unbalanced braces")

      if i == 0 and ph != [], do: bad("#{label}: the command itself (first word) cannot contain a placeholder")

      for n <- ph, n not in names and n not in extra do
        also = if extra == [], do: "", else: "; also " <> Enum.map_join(extra, ", ", &"{#{&1}}")

        bad(
          "#{label}: unknown placeholder {#{n}} (declared args: #{if names == [], do: "none", else: Enum.join(names, ", ")}#{also})"
        )
      end
    end)

    toks
  end

  defp parse_arg_spec!(name, raw) do
    unless obj?(raw), do: bad("args.#{name}: an object (enum | pattern | type:int)")
    r = plain(raw)
    for k <- Map.keys(r), k not in @arg_keys, do: bad(~s(args.#{name}: unknown key "#{k}"))
    kinds = Enum.count([Map.has_key?(r, "enum"), Map.has_key?(r, "pattern"), r["type"] == "int"], & &1)
    if kinds != 1, do: bad(~s[args.#{name}: exactly one of enum, pattern or type:"int" (no free-form values)])
    if Map.has_key?(r, "type") and r["type"] not in ["int", "string"], do: bad("args.#{name}.type: string or int")

    %{"type" => if(r["type"] == "int", do: "int", else: "string")}
    |> spec_enum(r, name)
    |> spec_pattern(r, name)
    |> spec_int(r, name)
    |> spec_dash(r, name)
    |> spec_description(r)
    |> spec_default(r, name)
  end

  defp spec_enum(spec, r, name) do
    if Map.has_key?(r, "enum") do
      e = r["enum"]

      if not is_list(e) or e == [] or Enum.any?(e, &(not is_binary(&1) or &1 == "" or String.length(&1) > @max_arg_len)),
        do: bad("args.#{name}.enum: a non-empty list of strings")

      Map.put(spec, "enum", e)
    else
      spec
    end
  end

  defp spec_pattern(spec, r, name) do
    if Map.has_key?(r, "pattern") do
      p = r["pattern"]

      if not is_binary(p) or p == "" or String.length(p) > 300,
        do: bad("args.#{name}.pattern: a regular expression (≤ 300 chars)")

      case Regex.compile("^(?:#{p})$", "u") do
        {:ok, _} -> Map.put(spec, "pattern", p)
        {:error, {m, _}} -> bad("args.#{name}.pattern: #{m}")
      end
    else
      spec
    end
  end

  defp spec_int(spec, r, name) do
    if spec["type"] == "int" do
      spec =
        Enum.reduce(["min", "max"], spec, fn k, s ->
          case Map.fetch(r, k) do
            {:ok, v} when is_integer(v) -> Map.put(s, k, v)
            {:ok, _} -> bad("args.#{name}.#{k}: an integer")
            :error -> s
          end
        end)

      unless Map.has_key?(spec, "min") and Map.has_key?(spec, "max"),
        do: bad("args.#{name}: an int argument needs min and max")

      spec
    else
      if Map.has_key?(r, "min") or Map.has_key?(r, "max"), do: bad(~s(args.#{name}: min/max are for type:"int"))
      spec
    end
  end

  defp spec_dash(spec, r, name) do
    case Map.fetch(r, "allow_dash") do
      {:ok, b} when is_boolean(b) -> Map.put(spec, "allow_dash", b)
      {:ok, _} -> bad("args.#{name}.allow_dash: boolean")
      :error -> spec
    end
  end

  defp spec_description(spec, r),
    do:
      if(Map.has_key?(r, "description"),
        do: Map.put(spec, "description", String.slice(to_string(r["description"]), 0, 120)),
        else: spec
      )

  defp spec_default(spec, r, name) do
    if Map.has_key?(r, "default") do
      d = r["default"]
      d = if is_binary(d) or is_number(d) or is_boolean(d), do: js_string(d), else: ""

      case check_value(spec, d) do
        :ok -> Map.put(spec, "default", d)
        {:error, m} -> bad("args.#{name}.default: #{m}")
      end
    else
      spec
    end
  end

  defp js_string(v) when is_binary(v), do: v
  defp js_string(v) when is_float(v) and v == trunc(v), do: Integer.to_string(trunc(v))
  defp js_string(v), do: to_string(v)

  @doc "Check one value against its spec (same rules for defaults and requests)."
  def check_value(spec, v) do
    cond do
      String.length(v) > @max_arg_len ->
        {:error, "longer than #{@max_arg_len} characters"}

      Regex.match?(@ctl_re, v) ->
        {:error, "control characters are not allowed"}

      spec["type"] == "int" ->
        with true <- Regex.match?(~r/^-?\d+$/, v),
             n = String.to_integer(v),
             true <- n >= spec["min"] and n <= spec["max"] and abs(n) <= 9_007_199_254_740_991 do
          :ok
        else
          _ ->
            if Regex.match?(~r/^-?\d+$/, v),
              do: {:error, "an integer from #{spec["min"]} to #{spec["max"]}"},
              else: {:error, "an integer"}
        end

      v == "" ->
        {:error, "empty"}

      String.starts_with?(v, "-") and spec["allow_dash"] != true ->
        {:error, "must not start with '-' (it would be read as an option)"}

      spec["enum"] ->
        if v in spec["enum"], do: :ok, else: {:error, "one of #{Enum.join(spec["enum"], ", ")}"}

      spec["pattern"] ->
        if Regex.match?(Regex.compile!("^(?:#{spec["pattern"]})$", "u"), v),
          do: :ok,
          else: {:error, "must match #{spec["pattern"]}"}

      true ->
        :ok
    end
  end

  # ------------------------------------------------------------------ requests

  @doc "Validate requested args: only declared names; every value passes; defaults fill the rest."
  def validate_args(decl, given) do
    given = if given == nil, do: %{}, else: plain(given)

    if not is_map(given) do
      {:error, ["args: an object of name → value"]}
    else
      declared = Enum.map(decl.args, &elem(&1, 0))

      unknown =
        for k <- Map.keys(given),
            k not in declared,
            do:
              "args.#{k}: not an argument of #{decl.name} (declared: #{if declared == [], do: "none", else: Enum.join(declared, ", ")})"

      {errs, vals} =
        Enum.reduce(decl.args, {[], %{}}, fn {n, spec}, acc -> check_arg(acc, n, spec, given[n]) end)

      case unknown ++ Enum.reverse(errs) do
        [] -> {:ok, vals}
        es -> {:error, es}
      end
    end
  end

  defp check_arg({e, vs}, n, spec, raw) do
    v =
      cond do
        raw == nil -> if Map.has_key?(spec, "default"), do: {:ok, spec["default"]}, else: {:err, "args.#{n}: required"}
        is_binary(raw) or is_number(raw) or is_boolean(raw) -> {:ok, js_string(raw)}
        true -> {:err, "args.#{n}: a string, number or boolean"}
      end

    case v do
      {:err, m} ->
        {[m | e], vs}

      {:ok, s} ->
        case check_value(spec, s) do
          :ok -> {e, Map.put(vs, n, s)}
          {:error, m} -> {["args.#{n}: #{m}" | e], vs}
        end
    end
  end

  @doc "Replace placeholders token by token; a value is always one argv word."
  def build_argv(tokens, values) do
    Enum.map(tokens, fn t ->
      Regex.replace(@ph_re, t, fn _, n ->
        case Map.fetch(values, n) do
          {:ok, v} -> v
          :error -> raise ArgumentError, "no value for {#{n}}"
        end
      end)
    end)
  end

  def requester_mode(true, _mode, _role), do: "manager"
  def requester_mode(_, _mode, "reviewer"), do: nil
  def requester_mode(_, mode, _), do: mode

  def mode_allowed?(decl, mode), do: is_binary(mode) and mode in decl.modes

  @doc "Card/post title: declared `summary` template, else the values in declared order."
  def summary_of(%{summary: s}, values) when is_binary(s),
    do: Regex.replace(@ph_re, s, fn _, n -> Map.get(values, n, "") end)

  def summary_of(d, values) do
    case for({n, _} <- d.args, Map.has_key?(values, n), do: values[n]) do
      [] -> d.name
      vs -> "#{d.name} #{Enum.join(vs, " → ")}"
    end
  end

  @doc "Stable JSON (sorted keys), as TS `stable`."
  def stable(%__MODULE__.Obj{} = o), do: stable(plain(o))

  def stable(m) when is_map(m) do
    body =
      m
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort()
      |> Enum.map_join(",", fn {k, v} -> JSON.encode!(k) <> ":" <> stable(v) end)

    "{" <> body <> "}"
  end

  def stable(l) when is_list(l), do: "[" <> Enum.map_join(l, ",", &stable/1) <> "]"
  def stable(v), do: JSON.encode!(v)

  @doc "Hash of everything that decides what runs (a card is honoured only while it is unchanged)."
  def decl_hash(d) do
    exec = d |> Map.drop([:description, :summary]) |> Map.put(:args, Map.new(d.args))
    :crypto.hash(:sha256, stable(exec)) |> Base.encode16(case: :lower) |> binary_part(0, 16)
  end

  @doc """
  Does a standing human grant cover this request? `g` is `%{"id", "status", "source_by", "fields"}`.
  """
  def grant_covers?(g, name, values, mode, node, _now_ms \\ nil) do
    f = g["fields"] || %{}
    sc = f["scope"] || %{}

    f["role"] == "grant" and action_grant_class?(f["d12_class"]) and g["source_by"] == "human" and
      (g["status"] in [nil, ""] or g["status"] in ~w(active pinned confirmed)) and
      not (f["uses_left"] != nil and num(f["uses_left"]) <= 0) and
      is_list(sc["actions"]) and (name in sc["actions"] or "*" in sc["actions"]) and
      (sc["modes"] == nil or (mode != nil and mode in sc["modes"])) and
      (sc["nodes"] == nil or node in sc["nodes"]) and
      Enum.all?(sc["args"] || %{}, fn {k, allowed} ->
        is_list(allowed) and Map.has_key?(values, k) and values[k] in Enum.map(allowed, &js_string/1)
      end)
  end

  defp num(n) when is_number(n), do: n

  defp num(s),
    do:
      (case Float.parse(to_string(s)) do
         {f, _} -> f
         _ -> 0
       end)

  @doc "Prompt lines for a session's mode."
  def prompt_lines(actions, mode) do
    actions
    |> Map.values()
    |> Enum.filter(&mode_allowed?(&1, mode))
    |> Enum.map(fn d ->
      bits =
        [
          "approve: " <>
            %{"ask" => "Lili taps a card", "grant" => "standing grant or card", "auto" => "none (runs at once)"}[
              d.approve
            ]
        ] ++
          if(d.health, do: ["health-checked"], else: []) ++ if(d.rollback, do: ["auto-rollback"], else: [])

      args = Enum.map_join(d.args, ", ", fn {n, s} -> arg_hint(n, s) end)
      "- `#{d.name}(#{args})` · #{Enum.join(bits, " · ")}#{if d.description, do: " — #{d.description}"}"
    end)
  end

  defp arg_hint(n, s) do
    shape =
      cond do
        s["enum"] -> Enum.join(s["enum"], "|")
        s["type"] == "int" -> "int #{s["min"]}..#{s["max"]}"
        true -> s["pattern"]
      end

    "#{n}=#{shape}#{if Map.has_key?(s, "default"), do: " (default #{s["default"]})"}"
  end
end
