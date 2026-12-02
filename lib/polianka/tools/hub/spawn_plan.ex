defmodule Polianka.Tools.Hub.SpawnPlan do
  @moduledoc """
  hub_spawn plan (TS children.ts `plan`, access/index.ts `normalizeAccess`): the child's
  settings, role and access, validated before anything is written. Pure.

      SpawnPlan.resolve(args, parent_family, actor)
      #=> {:ok, %{mode, role, access, settings}} | {:error, msg}

  * settings: Access / Pace / Plan from `access`, `pace` and `plan`; a `preset` (build | research |
    ops | studio, also accepted as the legacy `mode`) is only a shortcut that supplies the three
    values, which the single arguments then override. Without any, read · solo · plan off.
  * `access` is a tag list (`["code", "jobs"]` or "code,jobs"); an object {write, commit, network,
    jobs, data_write, notes} (or its JSON) instead edits the declared sandbox access.
  * `mode` of the plan is the legacy value stored with the row: the preset the settings equal, else
    their family. `family` (internal) picks the role texts and child-role rules.
  * a non-human caller may not spawn treevee (kind_not_allowed); a code session without Pace
    together is started by Lili, the manager or another such session.
  * role: a code caller's code children default to worker, otherwise the family's default child
    role; a role that doesn't fit falls back to that default.
  * access: the template of the settings and role with the given fields validated over it (errors
    listed); a code session that plans first also writes dev/specs/** (D56).
  """
  alias Polianka.Root.{Access, PromptKinds}
  alias Polianka.Settings

  @nets Polianka.Access.Policy.levels()
  @fields "an object {write, commit, network, jobs, data_write, notes}"

  def resolve(a, parent_family, actor) do
    with {:ok, settings} <- settings(a),
         family = Settings.family(settings),
         :ok <- allowed(a, family, parent_family, actor) do
      role = role(a["role"], family, parent_family)

      with {:ok, access} <- access(access_arg(a), settings, role),
           do:
             {:ok,
              %{
                mode: Settings.mode_of(settings),
                family: family,
                role: role,
                access: dev_specs(access, settings, role),
                settings: settings
              }}
    end
  end

  # the three settings of the new session: the preset's values (a shortcut) or read · solo · plan off,
  # then the single arguments over them
  defp settings(a) do
    given = (a["preset"] not in [nil, ""] && a["preset"]) || a["mode"]

    with {:ok, base} <- preset(given) do
      keys =
        for {k, v} <- [{"access", tags(a)}, {"pace", a["pace"]}, {"plan", a["plan"]}], v not in [nil, ""], do: {k, v}

      Enum.reduce_while(keys, {:ok, base}, fn {k, v}, {:ok, acc} ->
        case Settings.check(k, v) do
          {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
          {:error, e} -> {:halt, {:error, e}}
        end
      end)
      |> plan_needs_code()
    end
  end

  defp preset(g) when g in [nil, ""], do: {:ok, Settings.preset("research")}
  defp preset("treevee"), do: {:ok, Settings.preset("research")}

  defp preset(g) do
    case Settings.preset(g) do
      nil ->
        {:error,
         "preset: unknown #{inspect(g)} (#{Enum.join(Settings.preset_names(), ", ")}); give access, pace and plan instead"}

      p ->
        {:ok, p}
    end
  end

  defp plan_needs_code({:ok, %{"plan" => "first", "access" => acc} = s}) do
    if "code" in acc, do: {:ok, s}, else: {:error, "plan first needs code in access"}
  end

  defp plan_needs_code(other), do: other

  # access given as tags (a list or "code,jobs", `access_tags` the older name) is a setting; a map or a
  # JSON object is the declared sandbox access
  defp tags(a) do
    cond do
      is_list(a["access"]) -> a["access"]
      a["access_tags"] not in [nil, ""] -> a["access_tags"]
      tags_string?(a["access"]) -> a["access"]
      true -> nil
    end
  end

  defp tags_string?(s) when is_binary(s), do: String.trim(s) != "" and not String.starts_with?(String.trim(s), "{")
  defp tags_string?(_), do: false

  defp access_arg(a) do
    cond do
      is_map(a["access"]) -> a["access"]
      is_binary(a["access"]) and not tags_string?(a["access"]) -> a["access"]
      true -> nil
    end
  end

  defp allowed(a, family, parent_family, actor) do
    cond do
      actor == "human" ->
        :ok

      a["mode"] == "treevee" or a["role"] == "treevee_init" ->
        {:error, "kind_not_allowed: only Lili starts treevee sessions"}

      family == "build" and parent_family not in [nil, "build"] ->
        {:error,
         "kind_not_allowed: only Lili, the manager or a session with code access may spawn a session with code access"}

      true ->
        :ok
    end
  end

  defp role(given, family, parent_family) do
    dflt =
      if family == "build" and parent_family == "build", do: "worker", else: PromptKinds.default_child_role!(family)

    if is_binary(given) and given != "" and PromptKinds.role_allowed?(family, given, false),
      do: PromptKinds.normalize_role!(given),
      else: dflt
  end

  @doc "normalizeAccess: the template for settings (or a legacy preset name) and role with `raw` validated over it."
  def access(raw, settings, role) do
    t = Access.template_for(settings, role)

    case decode(raw) do
      nil -> {:ok, t}
      r when is_map(r) -> fields(r, t)
      _ -> {:error, "access: " <> @fields}
    end
  end

  defp decode(s) when is_binary(s) do
    case String.trim(s) do
      "" ->
        nil

      v ->
        case JSON.decode(v),
          do: (
            {:ok, m} -> m
            _ -> :bad
          )
    end
  end

  defp decode(x), do: x

  # split into per-field parsers in step 16 (module split)
  # credo:disable-for-next-line
  defp fields(r, t) do
    {errs, list} = {[], fn k, d, errs -> list(r, k, d, errs) end}
    {read, errs} = list.("read", t["read"] || ["**"], errs)
    {write, errs} = list.("write", t["write"], errs)
    {hosts, errs} = list.("job_hosts", t["job_hosts"] || [], errs)
    {dw, errs} = list.("data_write", t["data_write"], errs)
    {write, errs} = norm_paths("write", write, errs)
    {dw, errs} = norm_paths("data_write", dw, errs)

    net = net_level(r, t)
    errs = if net in @nets, do: errs, else: errs ++ ["network: off | hub-only | on (got #{r["network"]})"]
    {cwd, errs} = cwd(r["cwd"], errs)

    errs =
      errs ++ for p <- dw, not String.starts_with?(p, "/"), do: "data_write: absolute paths under data roots (got #{p})"

    a = %{
      "read" => read,
      "write" => write,
      "commit" => bool(r["commit"], t["commit"]),
      "network" => if(net in @nets, do: net, else: t["network"]),
      "jobs" => bool(r["jobs"], t["jobs"]),
      "job_hosts" => Enum.map(hosts, &String.downcase/1),
      "data_write" => dw,
      "notes" => if(r["notes"] in [nil, ""], do: nil, else: r["notes"] |> to_string() |> String.slice(0, 500))
    }

    a = if cwd, do: Map.put(a, "cwd", cwd), else: a
    notes = write_notes(r, write, dw)
    a = if notes != %{}, do: Map.put(a, "write_notes", notes), else: a

    if errs == [], do: {:ok, a}, else: {:error, "access: " <> Enum.join(errs, "; ")}
  end

  defp net_level(r, t) do
    if r["network"] == nil,
      do: t["network"],
      else:
        r["network"]
        |> to_string()
        |> String.trim()
        |> String.downcase()
        |> String.replace(~r/^(hub|hub_only)$/, "hub-only")
  end

  defp write_notes(r, write, dw) do
    for {k, v} <- if(is_map(r["write_notes"]), do: r["write_notes"], else: %{}),
        is_binary(v),
        String.trim(v) != "",
        k in write or k in dw,
        into: %{},
        do: {k, v |> String.trim() |> String.slice(0, 200)}
  end

  # F41: ".." is resolved lexically (relative entries against the topic root); entries that
  # climb out of the root, or contain NUL, are refused instead of passing a prefix test
  @vroot "/__topic_root__"
  @doc false
  def norm_path(p) do
    rel = not String.starts_with?(p, "/")

    case Polianka.PathSafe.normalize(p, @vroot) do
      :error -> :error
      {:ok, n} when rel and n == @vroot -> {:ok, "."}
      {:ok, n} when rel -> {:ok, String.replace_prefix(n, @vroot <> "/", "")}
      {:ok, n} -> {:ok, n <> if(String.ends_with?(p, "/") and n != "/", do: "/", else: "")}
    end
  end

  defp norm_paths(k, ps, errs) do
    Enum.reduce(ps, {[], errs}, fn p, {acc, errs} ->
      cond do
        not Polianka.PathSafe.dotdot?(p) and not String.contains?(p, <<0>>) ->
          {acc ++ [p], errs}

        true ->
          case norm_path(p) do
            {:ok, n} -> {acc ++ [n], errs}
            :error -> {acc, errs ++ ["#{k} #{inspect(p)}: leaves the topic root (no ..)"]}
          end
      end
    end)
    |> then(fn {acc, errs} -> {Enum.uniq(acc), errs} end)
  end

  defp list(r, k, d, errs) do
    case r[k] do
      nil ->
        {d, errs}

      s when is_binary(s) ->
        {[s] |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq(), errs}

      l when is_list(l) ->
        if Enum.all?(l, &is_binary/1),
          do: {l |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq(), errs},
          else: {d, errs ++ ["#{k}: a list of strings"]}

      _ ->
        {d, errs ++ ["#{k}: a list of strings"]}
    end
  end

  defp cwd(nil, errs), do: {nil, errs}

  defp cwd(c, errs) when is_binary(c) do
    v = c |> String.trim() |> String.trim_trailing("/") |> drop_dots()

    cond do
      v in ["", "."] ->
        {nil, errs}

      String.starts_with?(v, "/") or ".." in Path.split(v) ->
        {nil, errs ++ ["cwd: a folder relative to the root folder (got #{c})"]}

      true ->
        {v, errs}
    end
  end

  defp cwd(c, errs), do: {nil, errs ++ ["cwd: a folder relative to the root folder (got #{inspect(c)})"]}

  # "./sub" and "sub/./x" are "sub" and "sub/x"; an absolute path is left for the check above
  defp drop_dots("/" <> _ = v), do: v

  defp drop_dots(v) do
    case v |> Path.split() |> Enum.reject(&(&1 == ".")) do
      [] -> ""
      parts -> Path.join(parts)
    end
  end

  defp bool(nil, d), do: d
  defp bool(v, _) when is_boolean(v), do: v

  defp bool(v, d) when is_binary(v),
    do:
      case(String.downcase(v),
        do: (
          "true" -> true
          "false" -> false
          _ -> d
        )
      )

  defp bool(_, d), do: d

  # D56: a builder drafts its spec in dev/specs (hub_spec): a listed write with a note
  defp dev_specs(a, %{"access" => acc, "plan" => "first"}, role) when role != "reviewer" do
    if "code" not in acc or Enum.any?(a["write"], &(&1 in ["**", "dev/**", "dev/specs/**"])),
      do: a,
      else:
        a
        |> Map.update!("write", &(&1 ++ ["dev/specs/**"]))
        |> Map.update(
          "write_notes",
          %{"dev/specs/**" => "build spec drafts (hub_spec)"},
          &Map.put(&1, "dev/specs/**", "build spec drafts (hub_spec)")
        )
  end

  defp dev_specs(a, _, _), do: a
end
