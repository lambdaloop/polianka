defmodule Polianka.Tools.Files do
  require Logger
  @moduledoc """
  Edge-side file tools: `hub_spec`, `hub_fix`, `hub_studio`, ported from the TS runtime
  (`ext/src/runtime/root.ts:4907-4994`, `build/spec.ts`, `build/fix.ts`, `build/studio.ts`).

      Polianka.Tools.Files.call(ctx, "hub_spec", %{"op" => "draft", "title" => "x"})
      #=> {:ok, %{"text" => ..., "details" => ...}} | {:error, "refused: code: msg"}

  State lives in the topic folder (`ctx[:repo] || ctx.cwd`):
  `dev/specs/<task>.md`, `dev/topics/<topic>/build/{build,tasks}.json`, `build/snapshots/`,
  `dev/topics/<topic>/fix/F<n>.json`, `dev/topics/<topic>/studio/<set>.json`,
  `dev/sessions/<name>/studio/<set>/v<n>.<ext>`.

  Events (`build.gate`, `build.task`, `studio.version`, `post.created`, `ask.created`,
  `ask.cancelled`) go through `ctx[:emit]` (`fn type, node, payload, takeaway`), default
  `Polianka.Edge.Runtime.HostDeps.emit/4`, so the cards appear like the broker's.
  Ask ids are minted here (`a` <> ULID). Optional ctx: `:present` (`() -> bool`, Lili present;
  default true), `:now` (`() -> iso string`), `:session_name` (`sid -> name`),
  `:auto_add` (`sid, rel, note -> text | nil`, D56 access writes), `:fix_max`.

  Ask answers: `on_spec_answered/3` and `on_fix_answered/3` (TS `onAskAnswered`).
  """

  @sections ["Changes", "Files and interfaces", "Acceptance tests", "Out of scope"]
  @default_budget %{"lines" => 1500, "files" => 30}
  @small_fix_lines 150
  @small_fix_budget %{"lines" => 150, "files" => 6}
  @ask_body_max 1500
  @lock_files ~r/(^|\/)(?:[^\/]*\.lock|pixi\.lock|package-lock\.json|uv\.lock)$/
  @fix_max %{"lines" => 150, "files" => 5}
  @text_ext ~r/\.(md|markdown|tex|bib|rst|txt|qmd|org)$/i

  defmodule BuildError do
    defexception [:code, :message]
  end

  defp fail(code, msg), do: raise(BuildError, code: code, message: msg)

  # ============================================================== entry

  def call(ctx, tool, args) do
    case tool do
      "hub_spec" -> spec(ctx, args)
      "hub_fix" -> fix(ctx, args)
      "hub_studio" -> studio(ctx, args)
    end
  rescue
    e in BuildError -> {:error, "refused: #{e.code}: #{e.message}"}
  end

  # ============================================================== hub_spec

  defp spec(ctx, args) do
    s = ctx.session_id

    case to_string(args["op"] || "status") do
      "draft" ->
        r = draft(ctx, %{path: args["path"], title: args["title"], owner: s, suggestion: args["suggestion"]})
        added = auto_add(ctx, r.spec_path)

        {:ok,
         %{
           "text" =>
             "Spec #{if r.created, do: "created", else: "found"} at #{r.spec_path} (#{Path.join(repo(ctx), r.spec_path)}; state #{r.gate["state"]}).#{if added, do: " #{added}", else: ""} Fill its sections (Goal, Changes, Files and interfaces, Acceptance tests), then hub_spec{op:\"submit\"}.",
           "details" => %{"spec_path" => r.spec_path, "created" => r.created, "gate" => r.gate}
         }}

      "submit" ->
        spec_path =
          case args["path"] do
            p when is_binary(p) and p != "" ->
              p

            _ ->
              if blank?(args["title"]), do: throw_invalid("submit needs path (dev/specs/<task>.md) or, for a small fix, a title")
              d = draft(ctx, %{title: to_string(args["title"]), owner: s})
              auto_add(ctx, d.spec_path)
              d.spec_path
          end

        r = submit(ctx, %{path: spec_path, owner: s, revise: args["revise"] == true, label: args["label"], est_lines: args["est_lines"], title: args["title"], amend: args["amend"]})
        if r[:supersede_ask], do: cancel_ask(ctx, r.supersede_ask, "superseded")
        submit_reply(ctx, r, spec_path, args)

      "tasks" ->
        r = register_tasks(ctx, %{spec_path: to_string(args["path"]), path: args["tasks_path"], tasks: args["tasks"], node: s})
        ids = Enum.map_join(r["tasks"], ", ", & &1["id"])

        text =
          if r["ok"],
            do: "Registered #{length(r["tasks"])} task(s): #{ids}#{if r["warnings"] != [], do: "\nWarnings: #{Enum.join(r["warnings"], "; ")}", else: ""}",
            else: "Not registered: #{Enum.join(r["errors"], "; ")}"

        {:ok, %{"text" => text, "details" => r}}

      "summary" ->
        r = summary(ctx, %{path: to_string(args["path"]), text: to_string(args["text"] || ""), node: s})

        text =
          if r["ok"],
            do: "Summary checked: matches the spec (commit #{r["commit"] || "-"}).",
            else: "Summary mismatch: #{r["why"]}#{if r["outside"] != [], do: "; outside the spec: #{Enum.join(r["outside"], ", ")}", else: ""}"

        {:ok, %{"text" => text, "details" => r}}

      _ ->
        st = if args["path"], do: must_gate(ctx, args["path"]), else: load(ctx)
        {:ok, %{"text" => String.slice(JSON.encode!(st), 0, 4000), "details" => %{"status" => st}}}
    end
  catch
    {:invalid, msg} -> {:error, "invalid_args: #{msg}"}
  end

  defp throw_invalid(msg), do: throw({:invalid, msg})

  defp submit_reply(ctx, r, spec_path, args) do
    cond do
      r[:amended] ->
        am = r.amendment

        {:ok,
         %{
           "text" =>
             "Folded into the approved spec without a new approval (#{am["note"]}); recorded as an amendment. #{if am["added_files"] != [], do: "New files: #{Enum.join(am["added_files"], ", ")}. ", else: ""}Carry on; the open ask for the earlier text, if any, was withdrawn.",
           "details" => %{"amended" => true, "sha" => r.sha, "gate_files" => r.gate_files, "amendment" => am}
         }}

      r[:noop] == "approved" ->
        {:ok,
         %{
           "text" => "Already approved: #{spec_path} has not changed since Lili approved it (#{length(r.gate_files)} files). Carry on; no new approval is needed.",
           "details" => %{"noop" => "approved", "sha" => r.sha, "gate_files" => r.gate_files}
         }}

      r[:noop] == "pending" ->
        p = present?(ctx)

        {:ok,
         %{
           "text" => "Ask #{r.existing_ask} for this exact spec text is still open; no second ask was created. #{if p, do: "End your turn now; her answer arrives as a message.", else: "She is away; do only unblocked work."}",
           "details" => %{"ask" => r.existing_ask, "sha" => r.sha, "noop" => "pending", "terminate" => p}
         }}

      true ->
        ask_id = create_ask(ctx, r.ask)
        set_ask(ctx, spec_path, ask_id)

        if r[:fast] do
          decl = if args["label"] == "fix", do: "label fix", else: "about #{args["est_lines"]} lines"

          {:ok,
           %{
             "text" =>
               "Small-fix path: #{spec_path} is approved without waiting (advisory: declared #{decl}, budget #{@small_fix_lines} changed lines). Lili was told (ask #{ask_id}, non-blocking) and can still reject it; if she does you'll get a message to write a full spec. Edit, test, commit, then finish with hub_spec summary.",
             "details" => %{"ask" => ask_id, "sha" => r.sha, "gate_files" => r.gate_files, "fast" => true}
           }}
        else
          p = present?(ctx)

          {:ok,
           %{
             "text" =>
               "Spec submitted for Lili's approval (ask #{ask_id}; #{length(r.gate_files)} files). #{if p, do: "End your turn now; her answer arrives as a message.", else: "She is away; do only unblocked work."} Tracked code stays read-only until it's approved.",
             "details" => %{"ask" => ask_id, "sha" => r.sha, "gate_files" => r.gate_files, "terminate" => p}
           }}
        end
    end
  end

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
      s in ["", "null", "~"] -> nil
      s in ["true", "false"] -> s == "true"
      Regex.match?(~r/^-?\d+(\.\d+)?$/, s) -> if String.contains?(s, "."), do: String.to_float(s), else: String.to_integer(s)
      String.starts_with?(s, "{") and String.ends_with?(s, "}") ->
        s |> String.slice(1..-2//1) |> String.split(",") |> Enum.reduce(%{}, fn kv, acc ->
          case :binary.match(kv, ":") do
            {i, _} when i > 0 -> Map.put(acc, String.trim(binary_part(kv, 0, i)), parse_scalar(binary_part(kv, i + 1, byte_size(kv) - i - 1)))
            _ -> acc
          end
        end)
      String.starts_with?(s, "[") and String.ends_with?(s, "]") ->
        s |> String.slice(1..-2//1) |> String.split(",") |> Enum.map(&parse_scalar/1) |> Enum.reject(&is_nil/1)
      true -> String.replace(s, ~r/^["']|["']$/, "")
    end
  end

  defp file_of_bullet(item) do
    {tok, bt} =
      case Regex.run(~r/`([^`]+)`/, item) do
        [_, t] -> {t, true}
        _ -> {item |> String.trim() |> String.split(~r/\s+/) |> List.first() |> Kernel.||(""), false}
      end

    tok = if bt, do: tok, else: tok |> String.replace(~r/[:,;]$/, "") |> String.replace(~r/^\*\*(?=[^*])|(?<=[^*\/])\*\*$/, "")

    cond do
      tok == "" or Regex.match?(~r/\s/, tok) -> nil
      not Regex.match?(~r/[\/.*~]/, tok) -> nil
      true -> String.replace(tok, ~r/^\.\//, "")
    end
  end

  @doc "TS parseSpec: front matter, title, sections, gate_files, acceptance, errors."
  def parse_spec(text) do
    norm = normalize_spec(text)

    {front, body} =
      case Regex.run(~r/^---\n([\s\S]*?)\n---\n/, norm) do
        [all, fm] ->
          front =
            fm |> String.split("\n") |> Enum.reduce(%{}, fn line, acc ->
              case Regex.run(~r/^([A-Za-z_][\w-]*):\s*(.*)$/, line) do
                [_, k, v] -> Map.put(acc, k, parse_scalar(v))
                _ -> acc
              end
            end)

          {front, binary_part(norm, byte_size(all), byte_size(norm) - byte_size(all))}

        _ ->
          {%{}, norm}
      end

    title0 = if is_binary(front["title"]), do: front["title"], else: nil

    {sections, order, title, _cur, _fence} =
      body |> String.split("\n") |> Enum.reduce({%{}, [], title0, nil, false}, fn line, {secs, ord, title, cur, fence} ->
        fence = if String.starts_with?(line, "```"), do: not fence, else: fence

        {title, h2} =
          if fence do
            {title, nil}
          else
            title = case Regex.run(~r/^# (.+)$/, line) do
              [_, t] when is_nil(title) -> String.trim(t)
              _ -> title
            end
            {title, case Regex.run(~r/^## (.+?)\s*$/, line) do
              [_, h] -> String.trim(h)
              _ -> nil
            end}
          end

        cond do
          h2 -> {Map.put(secs, h2, ""), if(h2 in ord, do: ord, else: ord ++ [h2]), title, h2, fence}
          cur -> {Map.update!(secs, cur, &(&1 <> line <> "\n")), ord, title, cur, fence}
          true -> {secs, ord, title, cur, fence}
        end
      end)

    find = fn name -> Enum.find(order, &(String.downcase(&1) == String.downcase(name))) end

    errors =
      Enum.flat_map(@sections, fn s ->
        k = find.(s)

        cond do
          is_nil(k) or String.trim(sections[k]) == "" -> ["missing section \"## #{s}\" (or it is empty)"]
          Regex.match?(~r/^\s*[-*]\s*…\s*$/u, String.trim(sections[k])) or String.contains?(sections[k], "path/to/file.py") -> ["\"## #{s}\" still has the skeleton placeholder"]
          true -> []
        end
      end)

    bullets = fn
      nil -> []
      sec -> sections[sec] |> String.split("\n") |> Enum.flat_map(fn l ->
        case Regex.run(~r/^\s*(?:[-*+]|\d+[.)])\s+(.*)$/, l) do
          [_, x] when x != "" -> [x]
          _ -> []
        end
      end)
    end

    gate_files =
      bullets.(find.("Files and interfaces")) |> Enum.map(&file_of_bullet/1) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    acceptance = bullets.(find.("Acceptance tests"))

    errors =
      errors ++
        if(find.("Files and interfaces") && gate_files == [], do: ["\"## Files and interfaces\" lists no paths (one bullet per file or glob, e.g. \"- `src/x.py` — new CLI\")"], else: []) ++
        if(find.("Acceptance tests") && acceptance == [], do: ["\"## Acceptance tests\" needs at least one runnable item (a bullet)"], else: [])

    %{front: front, title: title, sections: sections, order: order, gate_files: gate_files, acceptance: acceptance, errors: errors}
  end

  defp section(p, name), do: (k = Enum.find(p.order, &(String.downcase(&1) == String.downcase(name)))) && p.sections[k]

  def spec_skeleton(title, suggestion \\ nil) do
    "---\ntitle: #{title}\n#{if suggestion, do: "suggestion: #{suggestion}\n", else: ""}# diff_budget: {lines: 800, files: 20}\n# commit_policy: current_branch\n---\n# #{title}\n\n## Changes\n- …\n\n## Files and interfaces\n- `path/to/file.py` — what changes there\n\n## Acceptance tests\n- `pixi run pytest tests/test_x.py` passes\n\n## Out of scope\n- …\n"
  end

  defp slugify(s) do
    s |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-") |> String.replace(~r/^-+|-+$/, "") |> String.slice(0, 48) |> then(&if(&1 == "", do: "spec", else: &1))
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

  defp wild?(p), do: Regex.match?(~r/[*?\[{]/, p)

  def glob_covers(g, o) do
    cond do
      g == o -> true
      not wild?(o) -> glob_match(o, g)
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
    norm = fn t -> normalize_spec(t) |> String.split("\n") |> Enum.map(&String.trim_trailing/1) |> Enum.filter(&(String.trim(&1) != "")) end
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

  # ---------------------------------------------------------- storage

  defp repo(ctx), do: ctx[:repo] || ctx[:cwd] || fail("no_repo", "no topic folder for this session")
  defp dev_dir(ctx), do: ctx[:dev_dir] || Path.join(repo(ctx), "dev")
  defp topic_dir(ctx), do: Path.join([dev_dir(ctx), "topics", to_string(ctx.topic)])
  defp build_file(ctx), do: Path.join([topic_dir(ctx), "build", "build.json"])
  defp tasks_file(ctx), do: Path.join([topic_dir(ctx), "build", "tasks.json"])

  defp now(ctx), do: if(ctx[:now], do: ctx.now.(), else: DateTime.utc_now() |> DateTime.to_iso8601())

  defp read_json(f, default) do
    case File.read(f) do
      {:ok, b} -> case JSON.decode(b) do
        {:ok, v} -> v
        _ -> default
      end
      _ -> default
    end
  end

  defp write_json(f, v) do
    File.mkdir_p!(Path.dirname(f))
    Polianka.Persist.write_file!(f, JSON.encode!(v))
  end

  def load(ctx) do
    case read_json(build_file(ctx), nil) do
      %{"gates" => g} when is_list(g) -> g
      _ -> []
    end
  end

  defp save(ctx, gates), do: write_json(build_file(ctx), %{"schema" => "polianka.build/2", "gates" => gates})

  def get(ctx, p) do
    rel = rel(ctx, p)
    Enum.find(load(ctx), &(&1["spec_path"] == rel))
  end

  defp put(ctx, g), do: locked(build_file(ctx), fn -> put_locked(ctx, g) end)

  defp put_locked(ctx, g) do
    all = load(ctx)

    all =
      case Enum.find_index(all, &(&1["spec_path"] == g["spec_path"])) do
        nil -> all ++ [g]
        i -> List.replace_at(all, i, g)
      end

    save(ctx, all)
    g
  end

  defp rel(ctx, p) do
    r = repo(ctx)
    abs = Path.expand(p, r)

    case Path.relative_to(abs, r) do
      ^abs -> abs
      x -> x
    end
  end

  defp abs(ctx, rel), do: Path.expand(rel, repo(ctx))

  # Paths an agent may hand to hub tools: its topic folder/worktree and dev/sessions/<name>,
  # checked after resolving symlinks. Returns the resolved path.
  defp allowed_roots(ctx) do
    [ctx[:repo], ctx[:cwd], Path.join([dev_dir(ctx), "sessions", session_dir_name(ctx, ctx.session_id)])]
    |> Enum.reject(&is_nil/1) |> Enum.map(&Polianka.GitLock.realpath/1) |> Enum.uniq()
  end

  @doc false
  def contained!(ctx, p, what) do
    r = Polianka.GitLock.realpath(abs(ctx, to_string(p)))
    inside = Enum.any?(allowed_roots(ctx), &(r == &1 or String.starts_with?(r, &1 <> "/")))
    unless inside and ".git" not in Path.split(r),
      do: fail("outside", "#{what} #{p} is outside this session's folders (topic folder or worktree, dev/sessions/<you>); no symlinks out, no .git")
    r
  end

  # Serialize read-modify-write of one JSON state file across concurrent tool calls on this node.
  defp locked(key, fun), do: :global.trans({{__MODULE__, key}, self()}, fun, [node()], :infinity)

  defp must_gate(ctx, p), do: get(ctx, p) || fail("no_gate", "no build gate for #{p}; start with hub_spec{op:\"draft\"}")

  defp snapshot(ctx, rel, text, sha) do
    f = Path.join([topic_dir(ctx), "build", "snapshots", "#{slugify(Path.basename(rel, ".md"))}-#{String.slice(sha, 0, 12)}.md"])
    unless File.exists?(f), do: (File.mkdir_p!(Path.dirname(f)); Polianka.Persist.write_plain!(f, text))
    f
  rescue
    _ -> nil
  end

  defp read_snap(nil), do: nil
  defp read_snap(f), do: (case File.read(f) do
    {:ok, t} -> t
    _ -> nil
  end)

  # ---------------------------------------------------------- git

  defp git(dir, args, input \\ nil) do
    if input do
      tmp = Path.join(System.tmp_dir!(), "pl-git-#{System.unique_integer([:positive])}")
      Polianka.Persist.write_plain!(tmp, input)

      try do
        {out, code} = System.cmd("sh", ["-c", "git \"$@\" < \"$0\"", tmp | args], cd: dir, stderr_to_stdout: true, env: [{"GIT_OPTIONAL_LOCKS", "0"}])
        %{code: code, stdout: out}
      after
        File.rm(tmp)
      end
    else
      {out, code} = System.cmd("git", args, cd: dir, stderr_to_stdout: true, env: [{"GIT_OPTIONAL_LOCKS", "0"}])
      %{code: code, stdout: out}
    end
  rescue
    _ -> %{code: 1, stdout: ""}
  end

  defp toplevel(nil), do: nil

  defp toplevel(dir) do
    case git(dir, ["rev-parse", "--show-toplevel"]) do
      %{code: 0, stdout: o} -> (case String.trim(o) do
        "" -> nil
        t -> case File.read_link(t) do
          _ -> resolve(t)
        end
      end)
      _ -> nil
    end
  end

  defp resolve(t), do: (case :file.read_link_all(t) do
    {:ok, l} -> to_string(l)
    _ -> t
  end)

  defp repo_of(ctx, g), do: (g && g["repo"]) || repo(ctx)

  defp head(ctx, g) do
    case git(repo_of(ctx, g), ["rev-parse", "HEAD"]) do
      %{code: 0, stdout: o} -> String.trim(o)
      _ -> ""
    end
  end

  defp branch_name(ctx, g) do
    case git(repo_of(ctx, g), ["rev-parse", "--abbrev-ref", "HEAD"]) do
      %{code: 0, stdout: o} -> (case String.trim(o) do
        b when b in ["", "HEAD"] -> nil
        b -> b
      end)
      _ -> nil
    end
  end

  # ---------------------------------------------------------- events

  defp emit(ctx, type, node, payload, takeaway) do
    f = ctx[:emit] || (&Polianka.Edge.Runtime.HostDeps.emit/4)
    f.(type, node, Map.put_new(payload, "topic", ctx.topic), takeaway && String.slice(takeaway, 0, 200))
    :ok
  end

  defp emit_gate(ctx, op, g, node, extra, takeaway) do
    node = node || g["owner"]
    sha = (g["spec"] && g["spec"]["sha"]) || (g["submitted"] && g["submitted"]["sha"])

    emit(ctx, "build.gate", node, Map.merge(%{"op" => op, "node" => node, "spec_path" => g["spec_path"], "spec_sha" => sha, "state" => g["state"]}, extra),
      takeaway || "build gate #{op}: #{g["title"] || g["spec_path"]}")
  end

  defp new_id(ctx), do: if(ctx[:new_id], do: ctx.new_id.(), else: Polianka.Tools.Id.ulid())

  @doc "Emit `ask.created` for an ask draft; returns the ask id (TS moduleAsk)."
  def create_ask(ctx, draft) do
    id = "a" <> new_id(ctx)

    ask =
      draft
      |> Map.merge(%{"id" => id, "node" => ctx.session_id, "session" => ctx.session_id, "status" => "open", "created_at" => now(ctx)})

    emit(ctx, "ask.created", ctx.session_id, ask, ask["takeaway"])
    id
  end

  defp cancel_ask(_ctx, nil, _), do: :ok
  defp cancel_ask(ctx, id, reason), do: emit(ctx, "ask.cancelled", ctx.session_id, %{"ask" => id, "reason" => reason}, nil)

  defp present?(ctx), do: if(ctx[:present], do: ctx.present.() != false, else: true)

  defp auto_add(ctx, rel) do
    if ctx[:auto_add] && !ctx[:is_root], do: ctx.auto_add.(ctx.session_id, rel, "spec draft #{Path.basename(rel, ".md")}")
  end

  defp blank?(s), do: not is_binary(s) or String.trim(s) == ""

  # ---------------------------------------------------------- spec ops

  def draft(ctx, a) do
    title = String.trim(to_string(a[:title] || ""))
    title = if title == "" and a[:path], do: Path.basename(a[:path], ".md"), else: title
    if title == "", do: fail("invalid", "give a title or a path (dev/specs/<task>.md)")
    rel = rel(ctx, a[:path] || "dev/specs/#{slugify(title)}.md")
    unless Regex.match?(~r/^dev\/specs\/[^\/]+\.md$/, rel), do: fail("bad_path", "specs live in dev/specs/<task>.md (got #{rel})")
    existing = get(ctx, rel)

    if existing && existing["owner"] && existing["owner"] != a.owner && existing["state"] != "done",
      do: fail("not_owner", "#{rel} is the gate of another session (#{existing["owner"]})")

    abs = abs(ctx, rel)

    created =
      if File.exists?(abs) do
        false
      else
        File.mkdir_p!(Path.dirname(abs))
        Polianka.Persist.write_plain!(abs, spec_skeleton(title, a[:suggestion]))
        true
      end

    grepo = toplevel(ctx[:cwd])

    g =
      if existing && existing["state"] != "done" do
        %{existing | "owner" => existing["owner"] || a.owner} |> Map.put("repo", existing["repo"] || grepo)
      else
        %{
          "spec_path" => rel, "owner" => a.owner, "state" => "drafting", "title" => title, "spec" => nil, "gate_files" => [],
          "repo" => grepo, "branch" => branch_name(ctx, %{"repo" => grepo}), "commit_policy" => ctx[:commit_policy] || "current_branch",
          "diff_budget" => @default_budget, "last_diff" => nil, "submitted" => nil, "summary" => nil, "sessions" => [a.owner],
          "suggestion" => a[:suggestion]
        }
      end

    put(ctx, g)
    unless existing, do: emit_gate(ctx, "state", g, a.owner, %{"by" => a.owner}, "build spec drafting: #{title}")
    %{spec_path: rel, created: created, gate: g}
  end

  def submit(ctx, a) do
    rel = rel(ctx, a.path)
    g = get(ctx, rel) || draft(ctx, %{path: rel, owner: a.owner, title: a[:title]}).gate
    if g["owner"] && g["owner"] != a.owner, do: fail("not_owner", "#{rel} belongs to #{g["owner"]}")
    if g["state"] == "done", do: fail("bad_state", "#{rel} is done; draft a new spec for new work")
    abs = abs(ctx, rel)
    unless File.exists?(abs), do: fail("not_found", "#{rel} does not exist")
    text = File.read!(abs)
    p = parse_spec(text)
    est = if is_number(a[:est_lines]), do: a[:est_lines], else: nil
    fast = String.downcase(to_string(a[:label] || "")) == "fix" or (est != nil and est < @small_fix_lines)
    if p.errors != [] and not fast, do: fail("invalid_spec", "fix the spec, then submit again: #{Enum.join(p.errors, "; ")}")
    sha = spec_sha(text)
    title = p.title || g["title"] || Path.basename(rel, ".md")
    spec = g["spec"]
    sub = g["submitted"]

    cond do
      spec && spec["sha"] == sha && g["state"] in ["approved", "integrating"] && !sub ->
        %{ask: nil, sha: sha, gate_files: g["gate_files"], title: title, noop: "approved"}

      sub && sub["ask"] && open_ask?(ctx, sub["ask"]) && sub["sha"] == sha ->
        %{ask: nil, sha: sha, gate_files: g["gate_files"], title: title, noop: "pending", existing_ask: sub["ask"]}

      true ->
        pending_open = !!(sub && sub["ask"] && open_ask?(ctx, sub["ask"]))
        supersede = if pending_open and sub["sha"] != sha, do: sub["ask"], else: nil
        submit_new(ctx, g, %{rel: rel, text: text, p: p, sha: sha, title: title, fast: fast, est: est, a: a})
        |> Map.put(:supersede_ask, supersede)
    end
  end

  defp open_ask?(ctx, id), do: if(ctx[:ask_open], do: ctx.ask_open.(id), else: true)

  defp submit_new(ctx, g, %{rel: rel, text: text, p: p, sha: sha, title: title, a: a} = s) do
    la = g["last_approved"]
    base = g["spec"] || la
    prev_text = read_snap((g["spec"] && g["spec"]["snap"]) || (la && la["snap"]))
    prev_files = cond do
      g["spec"] -> g["gate_files"]
      prev_text -> parse_spec(prev_text).gate_files
      true -> g["gate_files"]
    end
    widened = if base && p.errors == [], do: widened_files(prev_files, p.gate_files), else: []
    note = String.trim(to_string(a[:amend] || ""))

    cond do
      s.fast and is_nil(g["spec"]) ->
        fast_approve(ctx, g, s)

      # An amend (agent note, fast spec or text-only edit) never widens gate files: widening needs a new approval.
      base && base["sha"] != sha && widened == [] && (g["spec"] != nil or prev_text != nil) ->
        amend(ctx, g, %{text: text, p: p, sha: sha, note: if(note != "", do: note, else: "text-only revision, no new files"), kind: if(note != "", do: "requested", else: "auto"), owner: a.owner})

      true ->
        delta =
          if base && prev_text do
            {added, removed} = line_delta(prev_text, text)
            %{"added" => added, "removed" => removed, "added_files" => widened, "removed_files" => Enum.reject(prev_files, &(&1 in p.gate_files))}
          end

        if p.errors != [], do: fail("invalid_spec", "fix the spec, then submit again: #{Enum.join(p.errors, "; ")}")
        budget = if is_map(p.front["diff_budget"]), do: p.front["diff_budget"], else: %{}
        policy = if to_string(p.front["commit_policy"]) in ~w(current_branch branch_per_task none), do: p.front["commit_policy"], else: g["commit_policy"]
        revise = a[:revise] == true or g["state"] in ["approved", "integrating"] or base != nil
        snap = snapshot(ctx, rel, text, sha)
        keep = revise and g["spec"] != nil
        db = g["diff_budget"] || %{}

        g =
          Map.merge(g, %{
            "title" => title, "state" => if(keep, do: g["state"], else: "submitted"),
            "gate_files" => if(keep, do: g["gate_files"], else: p.gate_files),
            "diff_budget" => %{"lines" => num(budget["lines"]) || db["lines"] || 1500, "files" => num(budget["files"]) || db["files"] || 30},
            "commit_policy" => policy, "submitted" => %{"sha" => sha, "ask" => nil, "at" => now(ctx), "revise" => revise, "snap" => snap},
            "suggestion" => p.front["suggestion"] || g["suggestion"]
          })

        put(ctx, g)
        emit_gate(ctx, "spec_submitted", g, a.owner, %{"by" => a.owner, "spec_sha" => sha, "revise" => revise, "gate_files" => p.gate_files}, "build spec submitted: #{title}")

        ask = %{
          "kind" => "review",
          "takeaway" => String.slice("#{if delta, do: "Approve spec change", else: "Approve build spec"}: #{title}", 0, 120),
          "body" => ask_body(%{rel: rel, sha: sha, files: p.gate_files, changes: section(p, "changes") || "", revise: revise, owner: a.owner, delta: delta, fast: nil}),
          "options" => [
            %{"id" => "approve", "label" => "Approve", "consequence" => "the builder gets write access to the checkout; only the listed files may change"},
            %{"id" => "edit", "label" => "Approve with edits", "consequence" => "your text is appended under ## Approval notes, then approved"},
            %{"id" => "reject", "label" => "Reject", "consequence" => "back to drafting; your reason goes to the builder"}
          ],
          "recommended" => "approve", "allow_free_text" => true, "blocking" => true, "auto_assume" => false, "irreversible_class" => "build_spec",
          "gate" => %{"module" => "spec", "spec_path" => rel, "spec_sha" => sha, "revise" => revise},
          "meanwhile" => "the builder waits; nothing in the checkout changes"
        }

        %{ask: ask, sha: sha, gate_files: p.gate_files, title: title}
    end
  end

  defp num(n) when is_number(n) and n > 0, do: n
  defp num(_), do: nil

  defp amend(ctx, g, a) do
    la = g["last_approved"]
    prev = g["spec"] || la
    prev_text = read_snap((g["spec"] && g["spec"]["snap"]) || (la && la["snap"]))
    old = cond do
      g["spec"] -> g["gate_files"]
      prev_text -> parse_spec(prev_text).gate_files
      true -> g["gate_files"]
    end
    files = if a.p.errors != [], do: old, else: a.p.gate_files
    added = widened_files(old, files)
    removed = Enum.reject(old, &(&1 in files))
    at = now(ctx)
    snap = snapshot(ctx, g["spec_path"], a.text, a.sha)
    keep = g["spec"]
    note = String.slice(a.note, 0, 300)

    spec =
      %{"sha" => a.sha, "base_commit" => prev["base_commit"], "approved_at" => (keep && keep["approved_at"]) || at, "ask" => prev["ask"],
        "agreement" => (keep && keep["agreement"]) || g["last_agreement"], "rebound" => (keep && keep["rebound"]) || [], "snap" => snap}
      |> then(&if(keep && keep["auto"], do: Map.put(&1, "auto", true), else: &1))

    g =
      Map.merge(g, %{
        "spec" => spec, "state" => if(g["state"] == "integrating", do: "integrating", else: "approved"), "gate_files" => files, "submitted" => nil, "last_approved" => nil,
        "amendments" => (g["amendments"] || []) ++ [%{"at" => at, "sha" => a.sha, "note" => note, "kind" => a.kind, "added_files" => added, "removed_files" => removed}]
      })

    put(ctx, g)

    emit_gate(ctx, "spec_amended", g, a.owner,
      %{"by" => a.owner, "kind" => a.kind, "note" => note, "spec_sha" => a.sha, "gate_files" => files, "added_files" => added, "removed_files" => removed,
        "why" => %{"summary" => if(a.kind == "requested", do: "folded in without a new approval: #{a.note}", else: a.note), "by" => "agent", "rule" => "amend"}},
      "build spec amended#{if a.kind == "requested", do: " (as Lili asked)", else: ""}: #{g["title"] || g["spec_path"]}")

    %{ask: nil, sha: a.sha, gate_files: files, title: g["title"], amended: true, amendment: %{"note" => a.note, "added_files" => added, "removed_files" => removed}}
  end

  @doc "TS askBody: summary + link, never over #{@ask_body_max} chars."
  def ask_body(a) do
    link = "/n/#{a.owner || "root"}/doc/build_spec?path=#{URI.encode_www_form(a.rel) |> String.replace("+", "%20")}"

    head =
      cond do
        a.fast -> "**Small fix (#{if a.fast.label == "fix", do: "labelled fix", else: "about #{a.fast.est} lines"}), started without waiting for approval.** Reject it if this needs a full spec.\n\n"
        a.revise -> "**Revised spec** (the current approval stays until you approve this one).\n\n"
        true -> ""
      end

    n = length(a.files)
    files = if n > 0, do: "Files it may change (#{n}):\n#{a.files |> Enum.take(10) |> Enum.map_join("\n", &"- `#{&1}`")}#{if n > 10, do: "\n- … #{n - 10} more", else: ""}\n\n", else: ""
    clip = fn l -> if String.length(l) > 110, do: String.slice(l, 0, 107) <> "…", else: l end
    d = a.delta

    dl =
      if d do
        nf = if d["added_files"] != [], do: "; new files: #{d["added_files"] |> Enum.take(6) |> Enum.map_join(", ", &"`#{&1}`")}", else: ""
        lines = Enum.map(Enum.take(d["removed"], 6), &"− #{clip.(&1)}") ++ Enum.map(Enum.take(d["added"], 8), &"+ #{clip.(&1)}")
        "**Changed since you approved it** (+#{length(d["added"])} −#{length(d["removed"])} lines#{nf}):\n#{Enum.join(lines, "\n")}#{if length(d["added"]) > 8 or length(d["removed"]) > 6, do: "\n…", else: ""}\n\n"
      else
        ""
      end

    tail = "**[Open the full spec](#{link})** · `#{a.rel}` (sha #{String.slice(a.sha, 0, 12)})"
    room = @ask_body_max - String.length(head) - String.length(dl) - String.length(files) - String.length(tail) - 40
    ch = if Regex.match?(~r/^[-*]\s*…\s*$/u, String.trim(a.changes)), do: "", else: a.changes |> String.trim() |> String.replace(~r/\n{2,}/, "\n")

    changes =
      if room > 120 and ch != "" do
        if String.length(ch) > room, do: (String.slice(ch, 0, room) |> String.replace(~r/\s+\S*$/, "")) <> " …\n\n", else: ch <> "\n\n"
      else
        ""
      end

    body = head <> dl <> files <> changes <> tail

    if String.length(body) <= @ask_body_max,
      do: body,
      else: (String.slice(head <> dl, 0, max(0, @ask_body_max - String.length(tail) - 2)) |> String.trim_trailing()) <> "\n\n" <> tail
  end

  defp fast_approve(ctx, g, s) do
    at = now(ctx)
    label = if String.downcase(to_string(s.a[:label] || "")) == "fix", do: "fix", else: "small"
    files = if s.p.errors == [] and s.p.gate_files != [], do: s.p.gate_files, else: ["**"]

    g =
      Map.merge(g, %{
        "title" => s.title, "state" => "approved", "gate_files" => files, "submitted" => nil, "diff_budget" => @small_fix_budget,
        "fast" => %{"label" => label, "est_lines" => s.est, "at" => at},
        "spec" => %{"sha" => s.sha, "base_commit" => head(ctx, g), "approved_at" => at, "ask" => nil, "agreement" => nil, "rebound" => [], "auto" => true}
      })

    g = Map.put(g, "branch", g["branch"] || branch_name(ctx, g))
    put(ctx, g)
    decl = if label == "fix", do: "labelled fix", else: "about #{s.est} lines"

    emit_gate(ctx, "spec_approved", g, s.a.owner,
      %{"by" => "builder", "fast" => true, "label" => label, "est_lines" => s.est, "spec_sha" => s.sha, "gate_files" => files, "base_commit" => g["spec"]["base_commit"],
        "why" => %{"summary" => "small fix declared by the builder (#{decl}); no approval asked, Lili can reject it", "by" => "agent", "rule" => "small_fix"}},
      "small fix started without approval: #{s.title}")

    changes = section(s.p, "changes") || String.replace(s.text, ~r/^---[\s\S]*?---\n/, "")

    ask = %{
      "kind" => "review", "takeaway" => String.slice("Small fix started: #{s.title}", 0, 120),
      "body" => ask_body(%{rel: g["spec_path"], sha: s.sha, files: if(s.p.errors != [], do: [], else: s.p.gate_files), changes: changes, revise: false, owner: s.a.owner, delta: nil, fast: %{label: label, est: s.est}}),
      "options" => [
        %{"id" => "approve", "label" => "Fine as a small fix", "consequence" => "nothing changes"},
        %{"id" => "reject", "label" => "Needs a full spec", "consequence" => "the approval is withdrawn; the builder writes and submits a full spec"}
      ],
      "recommended" => "approve", "allow_free_text" => true, "blocking" => false, "auto_assume" => false, "irreversible_class" => nil,
      "gate" => %{"module" => "spec", "spec_path" => g["spec_path"], "spec_sha" => s.sha, "fast" => true},
      "meanwhile" => "the builder continues; it is already approved"
    }

    %{ask: ask, sha: s.sha, gate_files: files, title: s.title, fast: true}
  end

  def set_ask(ctx, p, ask_id) do
    g = must_gate(ctx, p)

    cond do
      g["submitted"] -> put(ctx, put_in(g, ["submitted", "ask"], ask_id))
      g["spec"] && g["spec"]["auto"] && !g["spec"]["ask"] -> put(ctx, put_in(g, ["spec", "ask"], ask_id))
      true -> g
    end
  end

  # ---------------------------------------------------------- answer (spec.ts onAskAnswered)

  @doc """
  Answer of a build_spec ask (TS spec.ts onAskAnswered). Returns `%{"outcome", "deliver", ...}`;
  the caller delivers `deliver`, appends `agreement` to the ledger, restarts `restart.sessions`.
  """
  def on_spec_answered(ctx, ask, ans) do
    rel = to_string(get_in(ask, ["gate", "spec_path"]) || "")
    g = must_gate(ctx, rel)
    opt = to_string(ans["option"] || "")
    text = ans["text"]
    node = g["owner"]
    sessions = Enum.uniq(Enum.reject([g["owner"] | g["sessions"] || []], &is_nil/1))

    cond do
      ans["actor"] != "human" ->
        %{"outcome" => "ignored", "deliver" => "A build spec is approved only by Lili; the ask stays open."}

      get_in(ask, ["gate", "fast"]) ->
        if opt == "reject" or (opt == "" and not blank?(text)) do
          g = Map.merge(g, %{"state" => "drafting", "spec" => nil, "fast" => nil, "submitted" => nil})
          put(ctx, g)
          emit_gate(ctx, "spec_rejected", g, node, %{"by" => "human", "why" => %{"summary" => text || "Lili wants a full spec", "by" => "human"}}, "small fix rejected: #{g["title"] || rel}")

          %{"outcome" => "rejected", "restart" => %{"sessions" => sessions},
            "deliver" => "Lili says this is not a small fix#{q(text)}. Stop editing, write the full spec in #{rel} (Changes, Files and interfaces, Acceptance tests, Out of scope) and submit it with hub_spec submit (without label fix)."}
        else
          %{"outcome" => "ignored", "deliver" => ""}
        end

      g["spec"] && g["spec"]["ask"] == ask["id"] ->
        %{"outcome" => "ignored", "deliver" => ""}

      # an answer to an older submission's ask never decides a newer one
      stale_answer?(g, ask) ->
        %{"outcome" => "ignored", "deliver" => "That answer was for an older version of #{rel}; the current submission still needs its own approval."}

      opt == "reject" or (opt == "" and blank?(text)) ->
        sub = g["submitted"]
        g = Map.merge(g, %{"state" => if(g["spec"] && sub && sub["revise"], do: g["state"], else: "drafting"), "submitted" => nil})
        put(ctx, g)
        emit_gate(ctx, "spec_rejected", g, node, %{"by" => "human", "why" => %{"summary" => text || "rejected by Lili", "by" => "human"}}, "build spec rejected: #{g["title"] || rel}")
        %{"outcome" => "rejected", "deliver" => "Lili rejected the spec #{rel}#{q(text)}. Revise it and submit again (hub_spec submit)."}

      not File.exists?(abs(ctx, rel)) ->
        %{"outcome" => "stale", "deliver" => "The spec #{rel} is gone; draft and submit it again."}

      true ->
        approve(ctx, g, rel, ask, opt, text, sessions)
    end
  end

  defp stale_answer?(g, ask) do
    asked = get_in(ask, ["gate", "spec_sha"])
    sub = g["submitted"]
    is_binary(asked) and is_map(sub) and sub["sha"] != asked and sub["ask"] != ask["id"]
  end

  defp q(t), do: if(blank?(t), do: "", else: ": \"#{t}\"")

  defp approve(ctx, g, rel, ask, opt, text, sessions) do
    abs = abs(ctx, rel)
    before = spec_sha(File.read!(abs))
    sub = g["submitted"]
    node = g["owner"]

    late =
      if sub && sub["sha"] != before do
        snap = read_snap(sub["snap"])
        cur = parse_spec(File.read!(abs))
        if snap && cur.errors == [] && widened_files(parse_spec(snap).gate_files, cur.gate_files) == [],
          do: "the file changed after you submitted it, but it lists no new files, so the approval covers the new text"
      end

    if sub && sub["sha"] != before && !late do
      g =
        Map.merge(g, %{
          "last_approved" => %{"sha" => sub["sha"], "snap" => sub["snap"], "base_commit" => (g["spec"] && g["spec"]["base_commit"]) || head(ctx, g), "ask" => ask["id"], "agreement" => nil},
          "state" => if(g["spec"] && sub["revise"], do: g["state"], else: "drafting"), "submitted" => nil
        })

      put(ctx, g)
      emit_gate(ctx, "state", g, node, %{"by" => "root", "why" => %{"summary" => "the spec changed after it was submitted; resubmit", "by" => "rule", "rule" => "spec_sha"}}, "build spec changed after submission: #{g["title"] || rel}")

      %{"outcome" => "stale",
        "deliver" => "The spec #{rel} changed after you submitted it and now lists new files, so Lili's approval doesn't cover it. Submit it again (hub_spec submit): ONE card will show her only what changed since the version she approved."}
    else
      if opt == "edit" and not blank?(text) do
        t = File.read!(abs) |> String.trim_trailing()
        t = t <> if(String.contains?(t, "\n## Approval notes\n"), do: "\n", else: "\n\n## Approval notes\n")
        Polianka.Persist.write_plain!(abs, t <> "- #{text |> String.trim() |> String.replace("\n", "\n  ")} (Lili, #{String.slice(now(ctx), 0, 10)})\n")
      end

      body = File.read!(abs)
      sha = spec_sha(body)
      p = parse_spec(body)

      if p.errors != [] do
        %{"outcome" => "stale", "deliver" => "The spec #{rel} no longer has the four required sections (#{Enum.join(p.errors, "; ")}); fix and resubmit."}
      else
        at = now(ctx)
        prev_agreement = (g["spec"] && g["spec"]["agreement"]) || g["last_agreement"]
        prior_base = if g["spec"] && sub && sub["revise"], do: g["spec"]["base_commit"], else: (g["last_approved"] && g["last_approved"]["base_commit"]) || head(ctx, g)

        g =
          Map.merge(g, %{
            "state" => "approved", "last_approved" => nil, "gate_files" => p.gate_files, "submitted" => nil,
            "spec" => %{"sha" => sha, "base_commit" => prior_base, "approved_at" => at, "ask" => ask["id"], "agreement" => prev_agreement, "rebound" => [], "snap" => snapshot(ctx, rel, body, sha)},
            "amendments" => (g["amendments"] || []) ++ if(late, do: [%{"at" => at, "sha" => sha, "note" => "edited after submission, no new files", "kind" => "auto", "added_files" => [], "removed_files" => []}], else: [])
          })

        g = Map.put(g, "branch", g["branch"] || branch_name(ctx, g))
        put(ctx, g)
        emit_gate(ctx, "spec_approved", g, node, %{"by" => "human", "spec_sha" => sha, "gate_files" => g["gate_files"], "ask" => ask["id"], "base_commit" => prior_base}, "build spec approved: #{g["title"] || rel}")
        notes = if opt == "edit" and not blank?(text), do: " with notes (appended under ## Approval notes): \"#{String.trim(text)}\"", else: ""

        %{
          "outcome" => "approved",
          "deliver" => "Lili approved your spec #{rel} (sha #{String.slice(sha, 0, 12)})#{notes}#{if late, do: "; #{late}", else: ""}. You may now change only these files: #{Enum.join(g["gate_files"], ", ")}. Anything else is a deviation (hub_spec revise).",
          "agreement" => %{"type" => "agreement", "text" => "Build spec #{g["title"] || rel} approved", "tags" => ["build-spec-approved"], "links" => [rel], "meta" => %{"sha" => sha, "spec_path" => rel},
            "supersedes" => prev_agreement, "pinned" => true, "by" => %{"kind" => "system", "via" => "spec_approval"}, "source" => %{"by" => "auto"},
            "why" => %{"summary" => "Lili approved the spec (#{ask["id"]})", "by" => "human", "evidence" => [%{"ref" => ask["id"]}]}},
          "restart" => %{"sessions" => sessions}, "gate_files" => g["gate_files"]
        }
      end
    end
  end

  # ---------------------------------------------------------- tasks / summary

  defp load_tasks_all(ctx) do
    case read_json(tasks_file(ctx), nil) do
      %{"specs" => s} when is_list(s) -> s
      %{"spec_path" => sp} = raw -> [%{"spec_path" => sp, "spec_sha" => raw["spec_sha"], "tasks" => raw["tasks"] || []}]
      _ -> []
    end
  end

  defp save_tasks_all(ctx, [one]), do: write_json(tasks_file(ctx), Map.put(one, "schema", "polianka.tasks/2"))
  defp save_tasks_all(ctx, all), do: write_json(tasks_file(ctx), %{"schema" => "polianka.tasks/2", "specs" => all})

  def tasks_of(ctx, p), do: (Enum.find(load_tasks_all(ctx), &(&1["spec_path"] == rel(ctx, p))) || %{})["tasks"] || []

  def validate_tasks(g, tasks) do
    {errors, _} =
      tasks |> Enum.with_index(1) |> Enum.reduce({[], MapSet.new()}, fn {t, i}, {errs, ids} ->
        id = t["id"] || "##{i}"
        e = []
        e = if t["id"] && !Regex.match?(~r/^B\d+$/, t["id"]), do: e ++ ["#{id}: task ids are B<n>"], else: e
        e = if t["id"] && MapSet.member?(ids, t["id"]), do: e ++ ["#{id}: duplicate id"], else: e
        e = if blank?(t["title"]), do: e ++ ["#{id}: title missing"], else: e
        owns = if is_list(t["owns"]), do: t["owns"], else: []
        e = if owns == [], do: e ++ ["#{id}: owns must list the files it changes"], else: e
        e = e ++ for o <- owns, not Enum.any?(g["gate_files"], &glob_covers(&1, o)), do: "owns_outside_spec: #{id} owns #{o}, which is not in the spec's Files and interfaces"
        e = e ++ for d <- t["deps"] || [], not Enum.any?(tasks, &(&1["id"] == d)), do: "#{id}: unknown dep #{d}"
        {errs ++ e, if(t["id"], do: MapSet.put(ids, t["id"]), else: ids)}
      end)

    idx = Enum.with_index(tasks, 1)

    warnings =
      for {a, i} <- idx, {b, j} <- idx, i < j,
          ov = Enum.filter(a["owns"] || [], fn x -> Enum.any?(b["owns"] || [], &globs_overlap(x, &1)) end),
          ov != [],
          do: "#{a["id"] || i} and #{b["id"] || j} overlap on #{Enum.join(ov, ", ")}: they can't be live at the same time"

    %{errors: errors, warnings: warnings}
  end

  def register_tasks(ctx, a) do
    g = must_gate(ctx, a.spec_path)
    unless g["state"] in ["approved", "integrating"], do: fail("spec_not_approved", "the spec #{g["spec_path"]} is #{g["state"]}; tasks are registered after approval")

    input =
      cond do
        is_list(a[:tasks]) -> a[:tasks]
        a[:path] ->
          case read_json(contained!(ctx, a.path, "tasks path"), nil) do
            nil -> fail("not_found", "can't read #{a.path}")
            l when is_list(l) -> l
            m -> m["tasks"]
          end
        true -> nil
      end

    unless is_list(input), do: fail("invalid", "give tasks:[{title, owns, deps?, accept?, budget?}] or a path to a JSON file with them")
    locked(tasks_file(ctx), fn -> register_tasks_locked(ctx, a, g, input) end)
  end

  defp register_tasks_locked(ctx, a, g, input) do
    all = load_tasks_all(ctx)
    cur = Enum.find(all, &(&1["spec_path"] == g["spec_path"])) || %{"spec_path" => g["spec_path"], "spec_sha" => g["spec"] && g["spec"]["sha"], "tasks" => []}
    used = for s <- all, t <- s["tasks"], n = fix_n(t["id"]), n > 0, do: n
    start = if used == [], do: 1, else: Enum.max(used) + 1

    {draft, _} = Enum.map_reduce(input, start, fn t, n -> if t["id"], do: {t, n}, else: {Map.put(t, "id", "B#{n}"), n + 1} end)
    v = validate_tasks(g, draft)

    if v.errors != [] do
      %{"ok" => false, "errors" => v.errors, "warnings" => v.warnings, "tasks" => cur["tasks"]}
    else
      {tasks, created} =
        Enum.reduce(draft, {cur["tasks"], []}, fn t, {ts, cr} ->
          old = Enum.find(ts, &(&1["id"] == t["id"]))
          nt = %{"id" => t["id"], "title" => to_string(t["title"]), "owns" => t["owns"] || [], "deps" => t["deps"] || [], "accept" => t["accept"] || [], "budget" => t["budget"],
                 "status" => (old && old["status"]) || "todo", "session" => old && old["session"], "commit" => old && old["commit"], "review" => old && old["review"]}
          if old, do: {Enum.map(ts, &if(&1["id"] == t["id"], do: nt, else: &1)), cr}, else: {ts ++ [nt], cr ++ [nt]}
        end)

      cur = %{cur | "tasks" => tasks} |> Map.put("spec_sha", g["spec"] && g["spec"]["sha"])
      save_tasks_all(ctx, Enum.reject(all, &(&1["spec_path"] == g["spec_path"])) ++ [cur])
      for t <- created, do: emit(ctx, "build.task", a.node, %{"op" => "created", "task" => Map.put(t, "spec", g["spec_path"])}, "build task #{t["id"]}: #{t["title"]}")
      %{"ok" => true, "errors" => [], "warnings" => v.warnings, "tasks" => tasks}
    end
  end

  # ---------------------------------------------------------- spec edited (R46, TS spec.ts onSpecEdited)

  @doc """
  The spec file changed (edit_doc, tool write/edit). Lili's edit of an approved spec re-binds (D36);
  an agent edit adds no files -> folded in as an amendment, adds files -> back to drafting (restart);
  an agent edit of a submitted spec withdraws the pending approval. No-op when the sha is unchanged.
  Returns `%{"op" => none|spec_rebound|spec_superseded|spec_stale|spec_amended, ...}`.
  """
  def on_spec_edited(ctx, spec_path, by, node \\ nil) when by in ["human", "agent"] do
    g = get(ctx, spec_path)
    cur_sha = fn g -> case File.read(abs(ctx, g["spec_path"])) do
      {:ok, t} -> spec_sha(t)
      _ -> nil
    end end
    g =
      if g && g["submitted"] && by == "human" do
        case cur_sha.(g) do
          nil -> g
          sha -> put(ctx, %{g | "submitted" => Map.put(g["submitted"], "sha", sha)})
        end
      else
        g
      end
    cond do
      g == nil -> %{"op" => "none"}
      g["submitted"] && by == "human" && !g["spec"] -> %{"op" => "none"}
      g["submitted"] && by == "agent" && !(g["spec"] && g["submitted"]["revise"]) ->
        if cur_sha.(g) == g["submitted"]["sha"] do
          %{"op" => "none"}
        else
          ask = g["submitted"]["ask"]
          g = put(ctx, Map.merge(g, %{"state" => "drafting", "submitted" => nil}))
          emit_gate(ctx, "state", g, node || g["owner"], %{"by" => node || "agent", "stale" => true, "ask" => ask,
            "why" => %{"summary" => "the spec changed after it was submitted; the pending approval was withdrawn — resubmit", "by" => "rule", "rule" => "spec_sha"}},
            "build spec changed after submission: #{g["title"] || g["spec_path"]} (approval request withdrawn)")
          %{"op" => "spec_stale", "ask" => ask,
            "deliver" => "You changed #{g["spec_path"]} after submitting it, so Lili's pending approval was withdrawn (it would approve a text that no longer exists). Finish editing, then submit again (hub_spec submit)."}
        end
      !g["spec"] or g["state"] not in ["approved", "integrating"] -> %{"op" => "none"}
      true -> spec_edited_approved(ctx, g, by, node)
    end
  end

  defp spec_edited_approved(ctx, g, by, node) do
    case File.read(abs(ctx, g["spec_path"])) do
      {:error, _} -> %{"op" => "none"}
      {:ok, text} ->
        sha = spec_sha(text)
        sessions = Enum.uniq(Enum.filter([g["owner"] | g["sessions"] || []], &is_binary/1))
        p = parse_spec(text)
        cond do
          sha == g["spec"]["sha"] -> %{"op" => "none"}
          by == "human" ->
            removed = Enum.reject(g["gate_files"], &(&1 in p.gate_files))
            added = Enum.reject(p.gate_files, &(&1 in g["gate_files"]))
            spec = Map.merge(g["spec"], %{"rebound" => (g["spec"]["rebound"] || []) ++ [%{"sha" => sha, "at" => now(ctx), "by" => "human"}],
                                          "sha" => sha, "snap" => snapshot(ctx, g["spec_path"], text, sha)})
            g = put(ctx, Map.merge(g, %{"spec" => spec, "gate_files" => p.gate_files}))
            emit_gate(ctx, "spec_rebound", g, g["owner"], %{"by" => "human", "spec_sha" => sha, "removed_files" => removed, "added_files" => added},
              "Lili edited the approved spec #{g["title"] || g["spec_path"]}; approval kept")
            changed = changed_since_base(ctx, g)
            out = Enum.filter(removed, fn f -> Enum.any?(changed, &(glob_match(&1, f) or &1 == f)) end)
            %{"op" => "spec_rebound", "removed_files" => removed, "added_files" => added,
              "deliver" => "Lili edited your spec #{g["spec_path"]}; the approval re-binds to the new version (sha #{String.slice(sha, 0, 12)}). Re-read it." <>
                if(added != [], do: " Added files: #{Enum.join(added, ", ")}.", else: "") <>
                if(removed != [], do: " Removed files: #{Enum.join(removed, ", ")}.", else: "") <>
                if(out != [], do: " You already changed #{Enum.join(out, ", ")}, which left the list: revert those changes.", else: "")}
          p.errors == [] and widened_files(g["gate_files"], p.gate_files) == [] ->
            am = amend(ctx, g, %{text: text, p: p, sha: sha, note: "edited the approved spec; no new files, so the approval carries over", kind: "auto", owner: node || g["owner"] || ""})
            %{"op" => "spec_amended", "added_files" => am.amendment["added_files"], "removed_files" => am.amendment["removed_files"],
              "deliver" => "Your edit of #{g["spec_path"]} adds no files to the approved list, so Lili's approval carries over; it is recorded as an amendment. (If Lili asked for the change, say so next time with hub_spec submit {amend: \"<what she asked>\"}; a change that adds files needs hub_spec submit.)"}
          true ->
            s = g["spec"]
            g = put(ctx, Map.merge(g, %{"last_approved" => %{"sha" => s["sha"], "snap" => s["snap"], "base_commit" => s["base_commit"], "ask" => s["ask"], "agreement" => s["agreement"]},
                                        "state" => "drafting", "spec" => nil, "submitted" => nil}))
            emit_gate(ctx, "spec_superseded", g, node || g["owner"], %{"by" => node || "agent", "spec_sha" => sha,
              "why" => %{"summary" => "an agent edited the approved spec; it needs re-approval", "by" => "rule", "rule" => "D36"}},
              "approved spec #{g["title"] || g["spec_path"]} edited by an agent: needs re-approval")
            %{"op" => "spec_superseded", "restart" => %{"sessions" => sessions},
              "deliver" => "You added files to the approved spec #{g["spec_path"]}, so the approval is paused (D36). If Lili asked for this change, run hub_spec submit {amend: \"<what she asked and who relayed it>\"}: it is recorded and no new approval is needed. Otherwise hub_spec submit asks her ONCE, showing only what changed since she approved."}
        end
    end
  end

  @doc """
  An agent write/edit of `path` (TS root.ts onAgentFileWrite): for a `dev/specs/*.md` file runs
  `on_spec_edited/4`, cancels a withdrawn ask, restarts gated sessions via `ctx[:restart]` and sends
  the `polianka.build_gate` note to the writer via `ctx[:send]`. Returns the on_spec_edited result.
  """
  def on_agent_file_write(ctx, path, cwd \\ nil) do
    rel = rel(ctx, Path.expand(to_string(path), cwd || repo(ctx)))
    if path && Regex.match?(~r/^dev\/specs\/[^\/]+\.md$/, rel) do
      r = on_spec_edited(ctx, rel, "agent", ctx.session_id)
      if r["op"] == "spec_stale" and r["ask"], do: cancel_ask(ctx, r["ask"], "spec_changed")
      with %{"sessions" => [_ | _] = ss} <- r["restart"], f when is_function(f, 1) <- ctx[:restart], do: f.(ss)
      if r["deliver"] && is_function(ctx[:send], 2), do: ctx.send.(ctx.session_id, "[polianka.build_gate] " <> r["deliver"])
      r
    else
      %{"op" => "none"}
    end
  rescue
    e in BuildError -> Logger.warning("spec edit check: #{e.message}"); %{"op" => "none"}
  end

  defp changed_since_base(ctx, g) do
    case g["spec"] && g["spec"]["base_commit"] do
      b when is_binary(b) and b != "" ->
        r = git(repo_of(ctx, g), ["diff", "--name-only", b])
        u = git(repo_of(ctx, g), ["ls-files", "--others", "--exclude-standard"])
        (String.split(r.stdout, "\n") ++ String.split(u.stdout, "\n")) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "dev/") or Polianka.GitIgnore.ignored?(&1))) |> Enum.uniq()
      _ -> []
    end
  end

  def summary(ctx, a) do
    g = must_gate(ctx, a.path)
    unless g["state"] in ["approved", "integrating"], do: fail("bad_state", "the spec #{g["spec_path"]} is #{g["state"]}; a summary comes after approved work")
    if String.length(String.trim(a.text)) < 20, do: fail("invalid", "text: what changed and why, vs the spec (a few lines)")
    g = put(ctx, %{g | "state" => "integrating"})
    emit_gate(ctx, "state", g, a.node, %{"by" => a.node}, "build integrating: #{g["title"] || g["spec_path"]}")
    changed = changed_since_base(ctx, g)
    gf = g["gate_files"]
    outside = Enum.filter(changed, fn c -> not Enum.any?(gf, &(glob_match(c, &1) or &1 == c)) and not Regex.match?(@lock_files, c) end)
    untouched = Enum.filter(gf, fn f -> not wild?(f) and not Enum.any?(changed, &(&1 == f or glob_match(&1, f))) end)
    open = Enum.filter(tasks_of(ctx, g["spec_path"]), &(&1["status"] != "done"))
    ok = outside == [] and open == []

    why =
      [outside != [] && "changed outside the spec: #{Enum.join(outside, ", ")}", open != [] && "tasks not done: #{Enum.map_join(open, ", ", & &1["id"])}",
       untouched != [] && "listed but unchanged: #{Enum.join(untouched, ", ")}"]
      |> Enum.filter(& &1) |> Enum.join("; ")
      |> then(&if(&1 == "", do: "every changed file is in the spec and all tasks are done", else: &1))

    commit = case head(ctx, g) do
      "" -> nil
      h -> h
    end

    g = Map.merge(g, %{"summary" => %{"text" => String.trim(a.text), "at" => now(ctx), "ok" => ok, "why" => why, "commit" => commit}, "state" => "done"})
    put(ctx, g)
    sum_file = abs(ctx, String.replace(g["spec_path"], ~r/\.md$/, ".summary.md"))
    Polianka.Persist.write_plain!(sum_file, "# What changed: #{g["title"] || g["spec_path"]}\n\n#{String.trim(a.text)}\n\n---\nRoot check: #{if ok, do: "ok", else: "MISMATCH"} — #{why}\n")

    emit_gate(ctx, "summary_checked", g, a.node,
      %{"by" => "root", "ok" => ok, "mismatch" => !ok, "why" => %{"summary" => why, "by" => "rule", "rule" => "summary_vs_spec"}, "commit" => commit, "outside" => outside,
        "untouched" => untouched, "summary_path" => rel(ctx, sum_file)},
      if(ok, do: "build done: #{g["title"] || g["spec_path"]}", else: "build summary mismatch: #{g["title"] || g["spec_path"]}"))

    %{"ok" => ok, "why" => why, "outside" => outside, "untouched" => untouched, "commit" => commit,
      "restart" => %{"sessions" => Enum.uniq(Enum.reject([g["owner"] | g["sessions"] || []], &is_nil/1))}}
  end

  # ============================================================== hub_fix

  defp fix_dir(ctx), do: Path.join(topic_dir(ctx), "fix")

  def fixes(ctx) do
    case File.ls(fix_dir(ctx)) do
      {:ok, names} ->
        names |> Enum.filter(&Regex.match?(~r/^F\d+\.json$/, &1)) |> Enum.map(&read_json(Path.join(fix_dir(ctx), &1), nil)) |> Enum.filter(&(is_map(&1) and fix_n(&1["id"]) > 0))
        |> Enum.sort_by(&fix_n(&1["id"]))
      _ -> []
    end
  end

  defp fix_n(id) do
    case is_binary(id) && Integer.parse(String.slice(id, 1..-1//1)) do
      {n, ""} -> n
      _ -> 0
    end
  end
  defp fix_get(ctx, id), do: read_json(Path.join(fix_dir(ctx), "#{id}.json"), nil)
  defp fix_save(ctx, r), do: write_json(Path.join(fix_dir(ctx), "#{r["id"]}.json"), r)

  defp fix_gate(ctx, op, r, extra \\ %{}, takeaway \\ nil) do
    emit(ctx, "build.gate", r["session"], Map.merge(%{"op" => op, "node" => r["session"], "fix" => r["id"], "diff_sha" => r["diff_sha"], "state" => r["state"]}, extra),
      takeaway || "fix #{r["id"]} #{String.replace(op, "fix_", "")}")
  end

  defp fix(ctx, args) do
    s = ctx.session_id

    if to_string(args["op"] || "submit") == "withdraw" do
      case fixes(ctx) |> Enum.filter(&(&1["session"] == s and &1["state"] == "submitted")) |> List.last() do
        nil ->
          {:ok, %{"text" => "No open fix submission.", "details" => %{}}}

        r ->
          r = %{r | "state" => "withdrawn"}
          fix_save(ctx, r)
          fix_gate(ctx, "fix_withdrawn", r)
          if r["ask"], do: cancel_ask(ctx, r["ask"], "withdrawn")
          {:ok, %{"text" => "Fix #{r["id"]} withdrawn.", "details" => %{"id" => r["id"], "cancel_ask" => r["ask"]}}}
      end
    else
      {rec, ask, cancel} = locked(fix_dir(ctx), fn -> fix_submit(ctx, args) end)
      if cancel, do: cancel_ask(ctx, cancel, "superseded")
      ask_id = create_ask(ctx, ask)
      fix_save(ctx, %{rec | "ask" => ask_id})
      p = present?(ctx)

      {:ok,
       %{
         "text" => "Fix #{rec["id"]} submitted (ask #{ask_id}). The root commits exactly this diff after Lili approves. #{if p, do: "End your turn now.", else: "She is away; do only unblocked work."}",
         "details" => %{"fix" => rec["id"], "ask" => ask_id, "terminate" => p}
       }}
    end
  end

  @doc "TS patchStats: files and changed lines of a unified diff."
  def patch_stats(patch) do
    strip = fn p -> p |> String.replace(~r/^"|"$/, "") |> String.replace(~r/^[ab]\//, "") end

    {files, add, del, _, _, _} =
      patch |> String.split("\n") |> Enum.reduce({[], 0, 0, 0, 0, nil}, fn line, {fs, a, d, ol, nl, op} ->
        cond do
          ol > 0 or nl > 0 ->
            cond do
              String.starts_with?(line, "+") -> {fs, a + 1, d, ol, nl - 1, op}
              String.starts_with?(line, "-") -> {fs, a, d + 1, ol - 1, nl, op}
              String.starts_with?(line, "\\") -> {fs, a, d, ol, nl, op}
              true -> {fs, a, d, ol - 1, nl - 1, op}
            end
          String.starts_with?(line, "diff --git ") ->
            case Regex.run(~r/^diff --git (\S+) (\S+)$/, line) do
              [_, _, b] -> {add_u(fs, strip.(b)), a, d, ol, nl, nil}
              _ -> {fs, a, d, ol, nl, nil}
            end
          String.starts_with?(line, "--- ") ->
            p = line |> String.slice(4..-1//1) |> String.split("\t") |> hd()
            {fs, a, d, ol, nl, if(p == "/dev/null", do: nil, else: strip.(p))}
          String.starts_with?(line, "+++ ") ->
            p = line |> String.slice(4..-1//1) |> String.split("\t") |> hd()
            fs = cond do
              p != "/dev/null" -> add_u(fs, strip.(p))
              op -> add_u(fs, op)
              true -> fs
            end
            {fs, a, d, ol, nl, op}
          true ->
            case Regex.run(~r/^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/, line) do
              [_ | caps] ->
                [o, n] = Enum.map(caps ++ List.duplicate("", 2 - length(caps)), fn "" -> 1; x -> String.to_integer(x) end)
                {fs, a, d, o, n, op}
              _ -> {fs, a, d, ol, nl, op}
            end
        end
      end)

    %{files: files, lines: add + del, added: add, deleted: del}
  end

  defp add_u(fs, f), do: if(f in fs, do: fs, else: fs ++ [f])

  def bad_paths(files) do
    Enum.filter(files, fn f ->
      f == "" or String.starts_with?(f, "/") or ".." in String.split(f, "/") or f == "dev" or String.starts_with?(f, "dev/") or f == ".git" or String.starts_with?(f, ".git/") or String.contains?(f, "/.git/")
    end)
  end

  defp session_dir_name(ctx, sid) do
    n = (ctx[:session_name] && ctx.session_name.(sid)) || sid
    String.replace(to_string(n), ~r/[^A-Za-z0-9._-]/, "_") |> String.replace(~r/^\./, "_") |> String.slice(0, 64)
  end

  defp sha_tagged(s), do: "sha256:" <> (:crypto.hash(:sha256, s) |> Base.encode16(case: :lower))

  defp fix_submit(ctx, a) do
    rc = String.trim(to_string(a["root_cause"] || ""))
    errs = (if rc == "", do: ["root_cause: one paragraph; its first line becomes the commit subject"], else: []) ++
           (if !a["diff_path"] && !a["worktree"], do: ["diff_path: the proposed diff (or worktree: your fix worktree)"], else: [])
    if errs != [], do: fail("invalid", Enum.join(errs, "; "))
    ids = Enum.map(fixes(ctx), &fix_n(&1["id"]))
    id = "F#{if ids == [], do: 1, else: Enum.max(ids) + 1}"

    {patch, diff_rel} =
      if a["worktree"] do
        f = ctx[:worktree] || fail("not_found", "no worktree manager")

        text =
          case f.(%{"op" => "diff", "name" => a["worktree"]}) do
            {:ok, %{"text" => t}} -> t
            {:ok, t} when is_binary(t) -> t
            other -> fail("not_found", "worktree diff failed: #{inspect(other)}")
          end
          |> full_wt_diff(ctx)

        rel = "dev/sessions/#{session_dir_name(ctx, ctx.session_id)}/fix/#{id}.patch"
        File.mkdir_p!(Path.dirname(abs(ctx, rel)))
        Polianka.Persist.write_plain!(abs(ctx, rel), text)
        {text, rel}
      else
        p = contained!(ctx, a["diff_path"], "diff_path")
        unless File.regular?(p), do: fail("not_found", "no diff at #{a["diff_path"]}")
        {File.read!(p), rel(ctx, p)}
      end

    if String.trim(patch) == "", do: fail("empty", "the diff is empty")
    st = patch_stats(patch)
    m = Map.merge(@fix_max, ctx[:fix_max] || %{})
    nf = length(st.files)

    if st.lines > m["lines"] or nf > m["files"],
      do: fail("too_big", "too big for a fix — draft a build spec (hub_spec): #{st.lines} changed lines in #{nf} files (limit #{m["lines"]} lines / #{m["files"]} files)")

    bad = bad_paths(patch_paths(patch))
    if bad != [], do: fail("bad_paths", "a fix may only change files of the main checkout (not dev/, .git or outside the repo): #{Enum.join(bad, ", ")}")
    chk = git(repo(ctx), ["apply", "--check", "--whitespace=nowarn", "-"], patch)

    if chk.code != 0,
      do: fail("not_applies", "the diff doesn't apply to the current checkout; rebase it on HEAD and resubmit: #{chk.stdout |> String.trim() |> String.slice(0, 500)}")

    cancel =
      Enum.reduce(fixes(ctx), nil, fn old, acc ->
        if old["session"] == ctx.session_id and old["state"] == "submitted" do
          old = Map.merge(old, %{"state" => "stale", "superseded_by" => id})
          fix_save(ctx, old)
          fix_gate(ctx, "fix_superseded", old, %{"superseded_by" => id})
          old["ask"]
        else
          acc
        end
      end)

    evidence = Enum.map(a["evidence"] || [], fn e when is_binary(e) -> %{"ref" => e}; e -> e end)

    rec = %{
      "schema" => "polianka.fix/1", "id" => id, "session" => ctx.session_id, "state" => "submitted", "root_cause" => rc, "evidence" => evidence,
      "diff_path" => diff_rel, "diff_sha" => sha_tagged(patch), "base_commit" => head(ctx, nil), "stats" => %{"lines" => st.lines, "files" => nf},
      "files" => st.files, "tests" => a["tests"] || [], "risk" => a["risk"], "ask" => nil, "commit" => nil, "why" => nil, "submitted_at" => now(ctx),
      "worktree" => a["worktree"]
    }

    fix_save(ctx, rec)
    fix_gate(ctx, "fix_submitted", rec, %{"stats" => rec["stats"], "files" => rec["files"]}, "fix #{id} submitted: #{rc |> String.split("\n") |> hd() |> String.slice(0, 100)}")
    {rec, fix_ask(rec, patch), cancel}
  end

  # hub_worktree diff text: a "N files, M lines" header, then the diff; a big diff is truncated
  # with the full text saved under dev/sessions. Never submit the truncated text as the fix.
  defp full_wt_diff(text, ctx) do
    [head | rest] = String.split(text, "\n", parts: 2)
    body = Enum.join(rest, "")
    cond do
      m = Regex.run(~r/\(truncated; full diff at (.+)\)$/, head) ->
        p = Polianka.GitLock.realpath(List.last(m))
        d = Polianka.GitLock.realpath(dev_dir(ctx))
        unless String.starts_with?(p, d <> "/"), do: fail("not_found", "the full worktree diff is not under dev/")
        case File.read(p) do
          {:ok, t} -> t
          _ -> fail("not_found", "the worktree diff was truncated and the full diff #{p} is unreadable")
        end
      Regex.match?(~r/^\d+ files, \d+ lines/, head) -> body
      true -> text
    end
  end

  @doc "Every path a patch touches, including rename/copy sources and deleted files."
  def patch_paths(patch) do
    strip = fn p -> p |> String.split("\t") |> hd() |> String.replace(~r/^"|"$/, "") |> String.replace(~r/^[ab]\//, "") end
    extra =
      for line <- String.split(patch, "\n"),
          [_, p] <- [Regex.run(~r/^(?:--- |rename from |copy from )(.+)$/, line)],
          q = strip.(p), q != "/dev/null", do: q
    Enum.uniq(patch_stats(patch).files ++ extra)
  end

  defp fix_ask(r, patch) do
    first = r["root_cause"] |> String.split("\n") |> hd() |> String.slice(0, 90)
    tests = if r["tests"] != [], do: Enum.map_join(r["tests"], "\n", fn t -> "- `#{t["cmd"]}`: #{t["before"] || "?"} → #{t["after"] || "?"}#{if t["where"], do: " (#{t["where"]})", else: ""}" end), else: "- (no tests given)"

    ev =
      if r["evidence"] != [],
        do: Enum.map_join(r["evidence"], "\n", fn e -> "- #{e["ref"]}#{if e["excerpt"], do: "\n  > " <> (e["excerpt"] |> String.replace("\n", "\n  > ") |> String.slice(0, 600)), else: ""}" end),
        else: "- (none)"

    shown = if String.length(patch) > 9000, do: String.slice(patch, 0, 9000) <> "\n… (truncated)\n", else: patch
    passing = r["tests"] != [] and Enum.all?(r["tests"], &Regex.match?(~r/pass|ok|green/i, to_string(&1["after"] || "")))

    %{
      "kind" => "review", "takeaway" => String.slice("Approve fix #{r["id"]}: #{first}", 0, 120),
      "body" => "**Root cause:** #{r["root_cause"]}\n\n**Evidence:**\n#{ev}\n\n**Tests:**\n#{tests}\n\n**Risk:** #{r["risk"] || "(not stated)"}\n\n**Diff** (#{r["stats"]["lines"]} lines, #{r["stats"]["files"]} files, #{String.slice(r["diff_sha"], 0, 19)}):\n```diff\n#{shown}```",
      "options" => [
        %{"id" => "approve", "label" => "Approve and commit", "consequence" => "the root applies exactly this diff and commits it"},
        %{"id" => "edit", "label" => "Edit diagnosis", "consequence" => "your text goes to the fix session; it resubmits"},
        %{"id" => "reject", "label" => "Reject", "consequence" => "nothing changes"},
        %{"id" => "spec", "label" => "Make it a build spec", "consequence" => "the session drafts a spec instead"}
      ],
      "recommended" => if(passing, do: "approve", else: nil), "allow_free_text" => true, "blocking" => true, "auto_assume" => false, "irreversible_class" => "fix_diff",
      "gate" => %{"module" => "fix", "fix" => r["id"], "diff" => if(String.length(patch) > 60000, do: nil, else: patch), "diff_sha" => r["diff_sha"], "diff_path" => r["diff_path"], "stats" => r["stats"]},
      "meanwhile" => "the fix session waits; the checkout is unchanged"
    }
  end

  @doc "fix_diff answer (TS fix.ts onAskAnswered): approve commits exactly the diff."
  def on_fix_answered(ctx, ask, ans) do
    id = to_string(get_in(ask, ["gate", "fix"]) || "")
    r = fix_get(ctx, id)
    opt = to_string(ans["option"] || "")
    text = ans["text"]

    cond do
      is_nil(r) -> %{"outcome" => "failed", "deliver" => "Fix #{id} has no record."}
      ans["actor"] != "human" -> %{"outcome" => "ignored", "deliver" => "A fix diff is approved only by Lili; the ask stays open."}
      r["state"] != "submitted" and not (r["state"] == "approved" and opt == "approve") -> %{"outcome" => "ignored", "deliver" => "Fix #{id} is #{r["state"]}; nothing to do."}
      true ->
        why = %{"summary" => if(blank?(text), do: "Lili chose #{if opt == "", do: "free text", else: opt}", else: "Lili: #{text}"), "by" => "human", "evidence" => [%{"ref" => ask["id"]}]}

        cond do
          opt == "approve" -> fix_commit(ctx, r, id, why, text)
          opt == "spec" ->
            r = Map.merge(r, %{"state" => "rejected", "why" => why, "note" => "converted to a build spec"})
            fix_save(ctx, r)
            fix_gate(ctx, "fix_to_spec", r, %{"by" => "human", "why" => why})
            %{"outcome" => "spec", "convert" => "spec", "deliver" => "Lili wants fix #{id} as a build spec instead. Draft it with hub_spec{op:\"draft\"} (link the diff #{r["diff_path"]}).#{if blank?(text), do: "", else: " Her note: \"#{text}\""}"}
          opt == "edit" or (opt == "" and not blank?(text)) ->
            r = Map.merge(r, %{"state" => "drafting", "why" => why})
            fix_save(ctx, r)
            fix_gate(ctx, "fix_edit", r, %{"by" => "human", "why" => why})
            %{"outcome" => "edit", "deliver" => "Lili edited the diagnosis of fix #{id}: \"#{text || ""}\". Update the diff and resubmit (hub_fix submit); this is a new F-number."}
          true ->
            r = Map.merge(r, %{"state" => "rejected", "why" => why})
            fix_save(ctx, r)
            fix_gate(ctx, "fix_rejected", r, %{"by" => "human", "why" => why})
            %{"outcome" => "rejected", "deliver" => "Lili rejected fix #{id}#{q(text)}."}
        end
    end
  end

  @doc """
  recovery_apply{kind: "fix", ref} (TS fix.ts applyApproved): re-run the commit of an approved fix whose
  commit was interrupted (record approved or still submitted). `{:ok, commit}` or `{:error, detail}`.
  """
  def apply_approved(ctx, id) do
    id = to_string(id || "")
    r = Regex.match?(~r/^F\d+$/, id) && fix_get(ctx, id)

    if is_map(r) and r["state"] in ["approved", "submitted"] do
      res = on_fix_answered(ctx, %{"id" => r["ask"] || "recovery", "gate" => %{"fix" => id}}, %{"option" => "approve", "actor" => "human", "via" => "recovery"})
      if res["outcome"] == "committed", do: {:ok, res["commit"]}, else: {:error, res["deliver"] || "not applicable"}
    else
      {:error, "fix #{id} is not awaiting a commit"}
    end
  end

  defp fix_commit(ctx, r, id, why, text) do
    patch = case File.read(abs(ctx, r["diff_path"])) do
      {:ok, p} -> p
      _ -> ""
    end

    if patch == "" or sha_tagged(patch) != r["diff_sha"] do
      r = Map.merge(r, %{"state" => "stale", "note" => "the diff file changed after submission"})
      fix_save(ctx, r)
      fix_gate(ctx, "fix_stale", r, %{"why" => %{"summary" => r["note"], "by" => "rule", "rule" => "diff_sha"}})
      %{"outcome" => "stale", "deliver" => "Fix #{id}: the diff file changed after you submitted it, so the approval doesn't bind. Resubmit (hub_fix submit)."}
    else
      fix_save(ctx, %{r | "state" => "approved"})
      subject = r["root_cause"] |> String.split("\n") |> hd() |> String.replace(~r/\s+/, " ") |> String.trim() |> String.slice(0, 72)

      case commit_patch(repo(ctx), patch, subject) do
        {:ok, sha, files} ->
          r = Map.merge(r, %{"state" => "committed", "commit" => sha, "why" => why})
          fix_save(ctx, r)
          fix_gate(ctx, "fix_committed", r, %{"commit" => sha, "by" => "human", "files" => files, "why" => why}, "fix #{id} committed as #{String.slice(sha, 0, 8)}: #{subject}")
          %{"outcome" => "committed", "commit" => sha, "remove_worktree" => r["worktree"],
            "deliver" => "Lili approved fix #{id}; the root committed it as #{String.slice(sha, 0, 12)} (\"#{subject}\").#{if blank?(text), do: "", else: " Her note: \"#{text}\""}"}

        {:error, code, detail} ->
          r = Map.merge(r, %{"state" => "stale", "note" => "#{code}: #{detail}"})
          fix_save(ctx, r)
          fix_gate(ctx, "fix_stale", r, %{"why" => %{"summary" => r["note"], "by" => "rule", "rule" => code}}, "fix #{id} no longer applies")
          %{"outcome" => "stale", "deliver" => "Fix #{id} was approved but no longer applies to the checkout (#{code}: #{detail}). Rebase the diff on HEAD and resubmit (hub_fix submit)."}
      end
    end
  end

  # apply + commit hold the repo's write lock (Polianka.GitLock), so they never race other
  # git writes from this node or leave a stale index.lock behind
  defp commit_patch(repo, patch, msg) do
    case Polianka.GitLock.with_lock(repo, fn -> commit_patch_locked(repo, patch, msg) end) do
      {:error, :lock_timeout} -> {:error, "busy", "another git write in #{repo} held the lock for 60 s"}
      r -> r
    end
  end

  defp commit_patch_locked(repo, patch, msg) do
    files = patch_paths(patch)
    dirty = git(repo, ["status", "--porcelain", "--" | files]).stdout |> String.split("\n") |> Enum.reject(&(String.trim(&1) == "")) |> Enum.map(&String.slice(&1, 3..-1//1))

    cond do
      files == [] -> {:error, "empty", "the diff is empty"}
      dirty != [] -> {:error, "conflict", "uncommitted changes in #{Enum.join(dirty, ", ")}"}
      (c = git(repo, ["apply", "--check", "--index", "--whitespace=nowarn", "-"], patch)).code != 0 -> {:error, "not_applies", String.trim(c.stdout) |> String.slice(0, 1000)}
      (c = git(repo, ["apply", "--index", "--whitespace=nowarn", "-"], patch)).code != 0 -> {:error, "not_applies", String.trim(c.stdout) |> String.slice(0, 1000)}
      (c = git(repo, ["commit", "-q", "-m", msg, "--" | files])).code != 0 ->
        git(repo, ["apply", "-R", "--index", "--whitespace=nowarn", "-"], patch)
        {:error, "commit_failed", String.trim(c.stdout) |> String.slice(0, 1000)}
      true -> {:ok, String.trim(git(repo, ["rev-parse", "HEAD"]).stdout), files}
    end
  end

  # ============================================================== hub_studio

  defp studio_file(ctx, set), do: Path.join([topic_dir(ctx), "studio", "#{set}.json"])

  defp studio_emit(ctx, op, s, v, extra \\ %{}, takeaway \\ nil) do
    emit(ctx, "studio.version", s["session"],
      Map.merge(%{"op" => op, "set" => s["set"], "v" => v && v["v"], "session" => s["session"], "post" => v && v["post"], "path" => v && v["path"], "files" => (v && v["files"]) || []}, extra),
      takeaway || "#{s["set"]} v#{(v && v["v"]) || "?"} #{op}")
  end

  defp studio(ctx, args) do
    if to_string(args["op"] || "version") == "discard" do
      set = studio_set!(args["set"])
      locked(studio_file(ctx, set), fn -> studio_discard(ctx, set, args) end)
    else
      r = locked(studio_file(ctx, studio_set!(args["set"])), fn -> studio_version(ctx, args) end)
      {:ok, %{"text" => "Posted #{args["set"]} v#{r.v}#{if r.notes != [], do: " (#{Enum.join(r.notes, "; ")})", else: ""}. Lili picks a version on the web; keep iterating only if asked.",
              "details" => %{"v" => r.v, "post" => r.post_draft}}}
    end
  end

  defp studio_set!(set) do
    unless is_binary(set) and String.length(set) <= 48 and Regex.match?(~r/^[a-z0-9][a-z0-9._-]*$/, set) and not String.contains?(set, ".."),
      do: fail("bad_name", "set: a slug (a-z, 0-9, . _ -)")
    set
  end

  defp studio_discard(ctx, set, args) do
      s = read_json(studio_file(ctx, set), nil) || fail("not_found", "no studio set #{set}")
      v = args["v"]
      ver = Enum.find(s["versions"], &(&1["v"] == v)) || fail("not_found", "no v#{v} in #{set}")
      ver = Map.put(ver, "discarded", true)
      s = %{s | "versions" => Enum.map(s["versions"], &if(&1["v"] == v, do: ver, else: &1))}
      write_json(studio_file(ctx, set), s)
      studio_emit(ctx, "discarded", s, ver)
      {:ok, %{"text" => "Discarded #{set} v#{v}.", "details" => ver}}
  end

  defp studio_version(ctx, a) do
    set = studio_set!(a["set"])

    sid = ctx.session_id
    s = read_json(studio_file(ctx, set), nil)
    if s && s["session"] != sid, do: fail("set_taken", "studio set #{set} belongs to another session (#{s["session"]}); pick another set name")
    if s && s["state"] == "closed", do: fail("closed", "studio set #{set} is closed")
    s = s || %{"schema" => "polianka.studio_set/2", "set" => set, "session" => sid, "mode" => ctx[:mode] || "studio", "versions" => [], "picked" => nil, "state" => "open"}
    v = ((List.last(s["versions"]) || %{})["v"] || 0) + 1
    srcs = Enum.filter([a["path"] | a["files"] || []], &(is_binary(&1) and &1 != ""))
    if srcs == [], do: fail("invalid", "give path (the artifact or text file) or files")
    dest_dir = Path.join([dev_dir(ctx), "sessions", session_dir_name(ctx, sid), "studio", set])
    real = Map.new(srcs, &{&1, contained!(ctx, &1, "path")})
    for f <- srcs, not File.regular?(real[f]), do: fail("not_found", "no file at #{f}")
    File.mkdir_p!(dest_dir)

    {out, src} =
      srcs |> Enum.with_index() |> Enum.map(fn {f, i} ->
        ab = real[f]
        ext = Path.extname(ab)
        dest = Path.join(dest_dir, if(i == 0, do: "v#{v}#{ext}", else: "v#{v}-#{i + 1}#{ext}"))
        same = Polianka.GitLock.realpath(dest) == ab
        if File.exists?(dest) and not same, do: fail("immutable", "studio versions are immutable; #{rel(ctx, dest)} exists — post a new version")
        unless same, do: File.cp!(ab, dest)
        r = rel(ctx, abs(ctx, f))
        {rel(ctx, dest), if(String.starts_with?(r, "/") or r == "dev" or String.starts_with?(r, "dev/"), do: nil, else: r)}
      end)
      |> Enum.unzip()

    src0 = real[hd(srcs)]
    params =
      Enum.find_value([String.replace(src0, ~r/\.[^.\/]+$/, "") <> ".params.json", src0 <> ".params.json"], fn c ->
        File.exists?(c) && contained!(ctx, c, "params file")
      end)

    {params_rel, notes} =
      cond do
        params ->
          d = Path.join(dest_dir, "v#{v}.params.json")
          if Path.expand(params) != Path.expand(d), do: File.cp!(params, d)
          {rel(ctx, d), []}
        Enum.all?(srcs, &Regex.match?(@text_ext, &1)) -> {nil, []}
        true -> {nil, ["params missing (no <name>.params.json next to the artifact)"]}
      end

    note = a["note"]
    ver = %{"v" => v, "post" => nil, "path" => hd(out), "files" => out, "src" => src, "note" => note, "at" => now(ctx), "params" => params_rel}
    from = Enum.reject(src, &is_nil/1)

    draft = %{
      "node" => sid, "takeaway" => String.slice("#{set} v#{v}#{if note, do: ": #{note}", else: ""}", 0, 120),
      "text" => "Version #{v} of #{set}#{if from != [], do: " (#{Enum.join(from, ", ")})", else: ""}.#{if note, do: "\n\n#{note}", else: ""}",
      "attachments" => Enum.map(out, &%{"path" => &1}), "studio" => %{"set" => set, "v" => v, "path" => hd(out)}
    }

    # the runtime's post (core §5 Post.studio): a post.created event with a minted id
    post_id = "p" <> new_id(ctx)
    emit(ctx, "post.created", sid, Map.merge(draft, %{"id" => post_id, "level" => "fyi", "attachments" => Enum.map(out, &%{"local_path" => &1, "kind" => "file", "name" => Path.basename(&1)})}), draft["takeaway"])
    ver = %{ver | "post" => post_id}
    s = %{s | "versions" => s["versions"] ++ [ver]}
    write_json(studio_file(ctx, set), s)
    studio_emit(ctx, "posted", s, ver, %{"note" => note, "src" => from}, "#{set} v#{v} posted")
    %{v: v, version: ver, post_draft: draft, notes: notes}
  end
end
