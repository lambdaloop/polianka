defmodule Polianka.Tools.Hub.SpawnPlan do
  @moduledoc """
  hub_spawn plan (TS children.ts `plan`, access/index.ts `normalizeAccess`): the child's
  mode, role and access, validated before anything is written. Pure.

      SpawnPlan.resolve(args, parent_mode, actor) #=> {:ok, %{mode, role, access}} | {:error, msg}

  * mode: the given one, else the caller's mode (a root caller: research). Unknown → error.
  * a non-human caller may not spawn treevee (kind_not_allowed); build is started by Lili,
    the manager or another build session.
  * role: a build caller's build children default to worker, otherwise the mode's default
    child role; a role that doesn't fit the mode falls back to that default.
  * access: the mode/role template with the given fields validated over it (errors listed);
    a build non-reviewer also writes dev/specs/** (D56).
  """
  alias Polianka.Root.{Access, PromptKinds, PromptError}

  @nets Polianka.Access.Policy.levels()
  @fields "an object {write, commit, network, jobs, data_write, notes}"

  def resolve(a, parent_mode, actor) do
    # a preset (build | research | ops | studio) stands in for the mode; pace / plan / access_tags
    # then override single settings of it
    given = a["mode"] || a["preset"]

    with :ok <- allowed(a, given || parent_mode, parent_mode, actor),
         {:ok, mode} <- mode(given || parent_mode),
         {:ok, settings} <- settings(a, mode) do
      role = role(a["role"], mode, parent_mode)

      with {:ok, access} <- access(access_arg(a, settings), mode, role),
           do:
             {:ok,
              %{
                mode: mode,
                role: role,
                access: dev_specs(access, mode, role),
                settings: settings
              }}
    end
  end

  # the three settings of the new session: the mode's preset with the given overrides; nil when none were
  # given (the session then shows the preset of its mode and what access it was granted)
  defp settings(a, mode) do
    keys = for k <- ~w(pace plan access_tags), a[k] not in [nil, ""], do: k

    if keys == [] and a["preset"] in [nil, ""] do
      {:ok, nil}
    else
      base = Polianka.Settings.preset(mode) || Polianka.Settings.preset("research")

      Enum.reduce_while(keys, {:ok, base}, fn k, {:ok, acc} ->
        name = if k == "access_tags", do: "access", else: k

        case Polianka.Settings.check(name, a[k]) do
          {:ok, v} -> {:cont, {:ok, Map.put(acc, name, v)}}
          {:error, e} -> {:halt, {:error, e}}
        end
      end)
    end
  end

  # access tags without an explicit access object: the mode's template with the tags applied
  defp access_arg(a, %{"access" => tags}) when is_list(tags) do
    cond do
      a["access"] not in [nil, ""] -> a["access"]
      a["access_tags"] in [nil, ""] -> nil
      true -> %{"commit" => "code" in tags, "jobs" => "jobs" in tags}
    end
  end

  defp access_arg(a, _), do: a["access"]

  defp mode(m) do
    {:ok, PromptKinds.normalize_mode!(m || "research")}
  rescue
    PromptError -> {:error, "mode: unknown #{m} (research, ops, build or studio)"}
  end

  defp allowed(a, mode, parent_mode, actor) do
    cond do
      actor == "human" ->
        :ok

      a["mode"] == "treevee" or a["role"] == "treevee_init" ->
        {:error, "kind_not_allowed: only Lili starts treevee sessions"}

      mode == "build" and parent_mode not in [nil, "build"] ->
        {:error, "kind_not_allowed: only Lili, the manager or a build session may spawn a build session"}

      true ->
        :ok
    end
  end

  defp role(given, mode, parent_mode) do
    dflt = if mode == "build" and parent_mode == "build", do: "worker", else: PromptKinds.default_child_role!(mode)

    if is_binary(given) and given != "" and PromptKinds.role_allowed?(mode, given, false),
      do: PromptKinds.normalize_role!(given),
      else: dflt
  end

  @doc "normalizeAccess: the template for mode/role with `raw` validated over it."
  def access(raw, mode, role) do
    t = Access.template_for(mode, role)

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
    v = c |> String.trim() |> String.trim_trailing("/")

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
  defp dev_specs(a, "build", role) when role != "reviewer" do
    if Enum.any?(a["write"], &(&1 in ["**", "dev/**", "dev/specs/**"])),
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
