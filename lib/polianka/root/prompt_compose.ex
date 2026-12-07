defmodule Polianka.Root.PromptCompose do
  @moduledoc """
  Layered prompt composition (port of ext/src/prompts/compose.ts + node.ts loader). Pure apart from `load_library/1`.

  A library is `%{shipped: %{id => PromptFile}, folder: %{id => PromptFile}, warnings: [String.t()]}`.
  `compose!/2` takes a map input (atom keys, see `ComposeInput` in the TS) and returns
  `%{sections: [{key, text}], record: map, warnings: [..]}`; sections are an ordered keyword-like list of string keys.
  """
  alias Polianka.Fs
  alias Polianka.Root.{PromptError, PromptFile, PromptKinds, PromptRules}
  alias Polianka.Settings

  @section_order ~w(polianka_base polianka_asks polianka_role polianka_overview polianka_ledger_card polianka_task polianka_presence)
  @folder_heading "## Folder additions"
  @oversize 40 * 1024

  def section_order, do: @section_order
  def folder_heading, do: @folder_heading

  # ------------------------------------------------------------------ library
  def empty_library, do: %{shipped: %{}, folder: %{}, warnings: []}

  require Logger

  @doc "Library from in-memory texts (ids without .md)."
  def library_from(shipped, folder \\ %{}) do
    lib = %{empty_library() | shipped: Map.new(shipped, fn {id, t} -> {id, PromptFile.parse!(t, id, "shipped")} end)}
    folder |> Enum.sort() |> Enum.reduce(lib, fn {id, t}, l -> add_folder(l, id, t) end)
  end

  @doc "Add a folder override; a bad file is skipped with a warning."
  def add_folder(lib, id, text) do
    %{lib | folder: Map.put(lib.folder, id, PromptFile.parse!(text, id, "folder", "dev/prompts/#{id}.md"))}
  rescue
    e in PromptError -> %{lib | warnings: lib.warnings ++ ["dev/prompts/#{id}.md skipped: #{e.message}"]}
  end

  @doc "Load shipped prompts from `shipped_dir` (raises on a bad file) and folder overrides from `<repo>/dev/prompts`."
  def load_library(opts) do
    dir = Keyword.fetch!(opts, :shipped_dir)
    # an unreadable file (permissions, deleted since the walk) is skipped with a warning, not a crash
    shipped =
      for id <- walk(dir), {:ok, t} <- [read_md(dir, id)], into: %{}, do: {id, PromptFile.parse!(t, id, "shipped")}

    lib = %{empty_library() | shipped: shipped}

    case Keyword.get(opts, :repo) do
      nil ->
        lib

      repo ->
        pdir = Path.join([repo, "dev", "prompts"])

        Enum.reduce(walk(pdir), lib, fn id, l ->
          case read_md(pdir, id) do
            {:ok, t} -> add_folder(l, id, t)
            {:error, why} -> %{l | warnings: l.warnings ++ ["dev/prompts/#{id}.md skipped: unreadable (#{why})"]}
          end
        end)
    end
  end

  defp read_md(dir, id) do
    f = Path.join(dir, id <> ".md")

    case File.read(f) do
      {:ok, t} ->
        {:ok, t}

      {:error, why} ->
        Logger.warning("prompt library: #{f} unreadable (#{:file.format_error(why)}); skipped")
        {:error, :file.format_error(why)}
    end
  end

  @doc """
  `load_library/1` cached in `:persistent_term`, keyed by `{shipped_dir, repo}`. A cheap
  signature (path, size, mtime of every `.md` file) is checked at most every 2 s, so an edited,
  added or removed prompt file reloads it; `reload_library/1` forces a reload.
  """
  @sig_ms 2_000
  def cached_library(opts) do
    key = {__MODULE__, :lib, opts[:shipped_dir], opts[:repo]}
    t = System.monotonic_time(:millisecond)
    every = Keyword.get(opts, :sig_ms, @sig_ms)

    # the check time lives in an atomics cell: persistent_term is only rewritten when the library
    # changed (each replacing put costs a global GC pass)
    case :persistent_term.get(key, nil) do
      # the signature (one stat per file) is checked at most every @sig_ms, not on each call
      {sig0, lib, at} when is_reference(at) ->
        if t - :atomics.get(at, 1) < every do
          lib
        else
          sig = signature(opts)

          if sig == sig0,
            do:
              (
                :atomics.put(at, 1, t)
                lib
              ),
            else: load_cached(key, opts, t)
        end

      _ ->
        load_cached(key, opts, t)
    end
  end

  defp load_cached(key, opts, t) do
    sig = signature(opts)
    lib = load_library(opts)
    at = :atomics.new(1, signed: true)
    :atomics.put(at, 1, t)
    :persistent_term.put(key, {sig, lib, at})
    lib
  end

  def reload_library(opts) do
    :persistent_term.erase({__MODULE__, :lib, opts[:shipped_dir], opts[:repo]})
    cached_library(opts)
  end

  defp signature(opts) do
    dirs = [opts[:shipped_dir]] ++ if(opts[:repo], do: [Path.join([opts[:repo], "dev", "prompts"])], else: [])

    for d <- dirs, id <- walk(d) do
      f = Path.join(d, id <> ".md")

      case :file.read_file_info(f, [:raw, {:time, :posix}]) do
        {:ok, {:file_info, size, _, _, _, mtime, _, _, _, _, _, _, _, _}} -> {f, size, mtime}
        _ -> {f, nil, nil}
      end
    end
  end

  defp walk(dir, rel \\ "") do
    case Fs.ls(Path.join(dir, rel)) do
      {:ok, names} ->
        names
        |> Enum.flat_map(fn n ->
          r = if rel == "", do: n, else: "#{rel}/#{n}"
          full = Path.join(dir, r)

          cond do
            Fs.dir?(full) -> walk(dir, r)
            Fs.regular?(full) and String.ends_with?(n, ".md") -> [String.slice(r, 0..-4//1)]
            true -> []
          end
        end)
        |> Enum.sort()

      _ ->
        []
    end
  end

  # ------------------------------------------------------------------ composition
  @doc """
  Ids of the polianka_role layers present in `files`, for the family's main role: one block per
  setting value (`settings/access/*`, `settings/pace/*`, `settings/plan/*`, from `settings`, the
  family's preset when nil), then the role file. `mode` is the prompt family (see `Settings.family/1`),
  which only picks the role text.
  """
  def role_layer_ids(files, mode, role, settings \\ nil) do
    ids = setting_layer_ids(files, mode, role, settings)

    cands =
      cond do
        role == "reviewer" -> ["reviewer"]
        role == "treevee_init" -> ["treevee/init"]
        role == "manager" or mode == nil -> [role]
        true -> ["#{mode}/#{role}", role]
      end

    role_file = Enum.find(cands, &Map.has_key?(files, &1))
    {if(role_file, do: ids ++ [role_file], else: ids), role_file}
  end

  defp setting_layer_ids(files, mode, role, settings) do
    if mode && role == PromptKinds.default_child_role!(mode) do
      for id <- Settings.block_ids(settings || Settings.preset(mode) || %{}), Map.has_key?(files, id), do: id
    else
      []
    end
  end

  defp hash_of(s), do: "sha256:" <> PromptFile.sha256hex(s)

  @doc """
  The rendered text of prompt blocks `ids` (shipped, then a folder override of the same id), for
  `inp` as `compose!/2` takes it. Used to tell a running session the rules of a setting that changed.
  Ids missing from the library are skipped.
  """
  def blocks_text!(lib, inp, ids) do
    mode = family_of(inp)
    vars = template_vars(inp, false, mode, inp[:role]) |> with_rules(lib, inp)

    ids
    |> Enum.flat_map(fn id -> Enum.reject([lib.shipped[id], lib.folder[id]], &is_nil/1) end)
    |> Enum.map_join("\n\n", fn f -> String.trim_trailing(PromptFile.render!(f.body, vars, f.id)) end)
  end

  @doc "Compose sections and the PromptRecord. Raises PromptError."
  def compose!(lib, inp) do
    root? = !!inp[:is_root]
    mode = if root?, do: nil, else: family_of(inp)
    role = checked_role!(inp, root?, mode)
    vars = template_vars(inp, root?, mode, role) |> with_rules(lib, inp)
    {base_text, asks, role_text, layers, sl_role} = render_layers(lib, inp, vars, root?, mode, role)

    ext = inp[:sections] || %{}
    task = if root?, do: nil, else: ext[:polianka_task]

    all = %{
      "polianka_base" => base_text,
      "polianka_asks" => asks,
      "polianka_role" => role_text,
      "polianka_overview" => if(root?, do: ext[:polianka_overview]),
      "polianka_ledger_card" => ext[:polianka_ledger_card],
      "polianka_task" => task,
      "polianka_presence" => ext[:polianka_presence]
    }

    sections = for k <- @section_order, (v = all[k]) not in [nil, ""], do: {k, v}

    bytes = byte_size(base_text <> role_text <> (task || ""))

    warnings =
      lib.warnings ++
        if(bytes > @oversize, do: ["prompt is #{round(bytes / 1024)} KB (> 40 KB): base+role+task"], else: [])

    record =
      prompt_record(inp, lib.shipped[sl_role], {layers, base_text, role_text, task}, {mode, role, bytes})
      |> with_rule_record(lib, inp)

    %{sections: sections, record: record, warnings: warnings}
  end

  # c12 rule fragments ({{rule_<name>}}) follow the records switch modes in inp[:record_modes]
  defp with_rules(vars, lib, inp), do: Map.merge(vars, PromptRules.vars(lib, inp[:record_modes], vars))

  # which text each fragment used, so a running session can be told when a rule changes; absent with no fragments
  defp with_rule_record(record, lib, inp) do
    case PromptRules.used(lib, inp[:record_modes]) do
      used when map_size(used) == 0 -> record
      used -> Map.put(record, :record_modes, used)
    end
  end

  # the prompt family: from the session's settings, else from a legacy mode name
  defp family_of(inp) do
    case inp[:settings] do
      %{} = s when map_size(s) > 0 -> Settings.family(s)
      _ -> PromptKinds.normalize_mode!(inp[:mode] || "")
    end
  end

  defp settings_label(inp, mode) do
    Settings.summary(inp[:settings] || Settings.preset(mode) || %{})
  end

  defp checked_role!(inp, root?, mode) do
    role =
      cond do
        root? -> "manager"
        inp[:role] != nil -> PromptKinds.normalize_role!(inp[:role])
        true -> PromptKinds.default_child_role!(mode)
      end

    if inp[:role] != nil and root? and PromptKinds.normalize_role!(inp[:role]) != "manager",
      do:
        raise(
          PromptError.new("role_not_allowed", "role #{inp[:role]} is not allowed for the topic root (manager only)")
        )

    unless PromptKinds.role_allowed?(mode, role, root?),
      do:
        raise(
          PromptError.new(
            "role_not_allowed",
            "role #{role} is not allowed for a #{if root?, do: "root", else: "child"} with these settings (#{mode || "none"})"
          )
        )

    role
  end

  defp template_vars(inp, root?, mode, role) do
    topic = inp.topic
    session = inp.session
    paths = inp.paths
    dev = dev_dir(paths)
    parent_name = parent_name(session, root?)
    where = "topic **#{topic.name}**"
    tdir = present(topic[:dir]) || topic.name
    pf = inp[:plan_fyi] || %{}
    run = inp[:run]
    label = if mode, do: settings_label(inp, mode), else: "none (topic manager)"

    %{
      "project" => topic.name,
      "topic_name" => topic.name,
      "topic_title" => topic[:title] || topic.name,
      "session_name" => session.name,
      "parent_name" => parent_name,
      "depth" => inp.depth,
      "max_depth" => inp.max_depth,
      "mode" => label,
      "settings" => label,
      "role" => role,
      "repo" => paths.repo,
      "dev" => dev,
      "session_dir" => session_dir(inp, root?, dev),
      "cwd" => paths[:cwd] || paths.repo,
      "topic_dir" => "#{dev}/topics/#{tdir}",
      "commit_policy" => inp[:commit_policy] || "current_branch",
      "access" => inp[:access] || "read-only",
      "run_name" => run && run.name,
      "run_dir" => run && "#{dev}/treevee/#{run.name}",
      "model" => inp.model,
      "thinking" => inp.thinking,
      "models" => inp[:models] || "(unknown: use the names Lili gives)",
      "identity_line" => identity_line(inp, root?, {mode, role}, {parent_name, where})
    }
    |> Map.merge(plan_fyi_vars(pf))
  end

  defp dev_dir(paths), do: paths[:dev] || String.replace(paths.repo, ~r/\/+$/, "") <> "/dev"

  defp parent_name(_session, true), do: "Lili"
  defp parent_name(session, false), do: session[:parent_name] || "your parent"

  defp session_dir(%{topic: topic, session: session, paths: paths}, root?, dev) do
    paths[:session_dir] ||
      "#{dev}/sessions/#{if root?, do: present(topic[:dir]) || session.name, else: session.name}"
  end

  defp identity_line(inp, true, _mode_role, {_parent_name, where}),
    do: "You are the manager of #{where}#{model_suffix(inp.model, inp.thinking)}."

  defp identity_line(inp, false, {mode, role}, {parent_name, where}) do
    "You are **#{inp.session.name}**, a #{role} session with #{settings_label(inp, mode)} (depth #{inp.depth}/#{inp.max_depth}) in #{where}, on #{inp.model} · #{inp.thinking}; you report to **#{parent_name}**."
  end

  # the root's model is only known once the view carries it: never print an empty "on  · "
  defp model_suffix(model, thinking) do
    case {present(model), present(thinking)} do
      {nil, _} -> ""
      {m, nil} -> ", on #{m}"
      {m, t} -> ", on #{m} · #{t}"
    end
  end

  defp plan_fyi_vars(pf) do
    hours = pf[:hours]

    %{
      "plan_fyi_jobs" => nn(pf[:jobs], 5),
      "plan_fyi_lines" => nn(pf[:lines], 300),
      "plan_fyi_spawns" => nn(pf[:spawns], 3),
      "plan_fyi_hours" => if(is_number(hours), do: "#{num(hours)} h", else: nn(hours, "an hour"))
    }
  end

  # layers accumulate in order through an agent-free reducer
  defp use_layer(f, layers, vars) do
    layer =
      if f.src == "shipped",
        do: %{id: f.id, src: "shipped", version: f.version, sha256: f.sha256},
        else: %{id: f.id, src: "folder", path: f.path, sha256: f.sha256}

    {String.trim_trailing(PromptFile.render!(f.body, vars, f.id)), layers ++ [layer]}
  end

  defp use_all(fs, layers, vars), do: Enum.map_reduce(fs, layers, fn f, l -> use_layer(f, l, vars) end)

  defp folder_block(fs, layers, vars) do
    if fs == [] do
      {"", layers}
    else
      {texts, l} = use_all(fs, layers, vars)
      {"\n\n#{@folder_heading}\n\n" <> Enum.join(texts, "\n\n"), l}
    end
  end

  defp base_layers(lib, vars, root?) do
    base = lib.shipped["base"] || raise PromptError.new("no_prompt_for", "no_prompt_for(base)")
    {base_text, layers} = use_layer(base, [], vars)
    {fb, layers} = folder_block(List.wrap(lib.folder["base"]), layers, vars)
    base_text = base_text <> fb
    sess = if root?, do: nil, else: lib.shipped["session"]

    {base_text, layers} =
      if sess,
        do: (fn {t, l} -> {base_text <> "\n\n" <> t, l} end).(use_layer(sess, layers, vars)),
        else: {base_text, layers}

    {asks, layers} = if f = lib.shipped["asks"], do: use_layer(f, layers, vars), else: {nil, layers}
    {base_text, asks, layers}
  end

  defp render_layers(lib, inp, vars, root?, mode, role) do
    {base_text, asks, layers} = base_layers(lib, vars, root?)
    {role_ids, sl_role} = shipped_role_ids(lib, inp, root?, mode, role)
    {role_texts, layers} = use_all(Enum.map(role_ids, &lib.shipped[&1]), layers, vars)
    {pl_ids, _} = role_layer_ids(lib.folder, mode, role, inp[:settings])
    {fr, layers} = folder_block(Enum.map(pl_ids, &lib.folder[&1]), layers, vars)
    {base_text, asks, Enum.join(role_texts, "\n\n") <> fr, layers, sl_role}
  end

  defp shipped_role_ids(lib, inp, root?, mode, role) do
    {sl_ids, sl_role} = role_layer_ids(lib.shipped, mode, role, inp[:settings])
    if sl_role == nil, do: raise(PromptError.new("no_prompt_for", "no_prompt_for(#{mode || "null"},#{role})"))
    explore? = (root? and inp[:explore]) && Map.has_key?(lib.shipped, "cycles")
    {if(explore?, do: sl_ids ++ ["cycles"], else: sl_ids), sl_role}
  end

  defp prompt_record(inp, role_file, {layers, base_text, role_text, task}, {mode, role, bytes}) do
    folder_layers = Enum.filter(layers, &(&1.src == "folder"))

    label =
      "#{role_file.id}@v#{role_file.version}" <>
        if(folder_layers == [],
          do: "",
          else: "+f:" <> String.slice(PromptFile.sha256hex(Enum.map_join(folder_layers, "\n", & &1.sha256)), 0, 6)
        )

    %{
      schema: "polianka.prompt/1",
      layers: layers,
      template_hash: hash_of(Enum.map_join(layers, "\n", &"#{&1.id}\t#{&1.src}\t#{&1.sha256}")),
      rendered_hash: hash_of(base_text <> "\n\0\n" <> role_text),
      task_card_hash: task && hash_of(task),
      ext_version: inp[:ext_version] || "0.0.0",
      label: label,
      composed_at: inp[:now] || DateTime.utc_now() |> DateTime.to_iso8601(),
      bytes: bytes,
      mode: mode,
      role: role
    }
  end

  defp nn(nil, d), do: d
  defp nn(v, _), do: v
  defp present(v) when v in [nil, ""], do: nil
  defp present(v), do: v
  defp num(n) when is_float(n) and n == trunc(n), do: trunc(n)
  defp num(n), do: n
end
