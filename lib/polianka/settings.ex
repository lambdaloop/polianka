defmodule Polianka.Settings do
  @moduledoc """
  Per-session settings that replace the single session type (`mode`) as what Lili reads and changes:

    * **Access** (`"access"`): a list of `read | code | jobs | data` (any mix). `read` is always
      implied, `code`/`jobs`/`data` come from the declared access (`commit`/`write`, `jobs`,
      `data_write`), so changing Access is a declared-access change (sandbox relaunch rules stay).
    * **Pace** (`"pace"`): `together | solo | tending`, how the session takes turns with Lili.
    * **Plan** (`"plan"`): `first | off`, whether it submits a plan and waits before editing.

  `mode` stays as the legacy type (roles, formats, child rules, old links). A session row carries
  `"settings"` once any of them was set or changed; rows without it (every session started before
  this existed) are mapped by `of_row/1` from the mode preset plus the access already granted, so no
  data needs rewriting.

  Pure: no process, no database.
  """

  # the empty declared access (same shape as Polianka.Access.blank/0, kept local so this module stays pure)
  @blank_access %{
    "read" => ["**"],
    "write" => [],
    "commit" => false,
    "network" => "off",
    "jobs" => false,
    "job_hosts" => [],
    "data_write" => [],
    "notes" => nil
  }

  @access_values ~w(read code jobs data)
  @paces ~w(together solo tending)
  @plans ~w(first off)

  @presets %{
    "build" => %{"access" => ["code"], "pace" => "solo", "plan" => "first"},
    "research" => %{"access" => ["read"], "pace" => "solo", "plan" => "off"},
    "ops" => %{"access" => ["jobs", "data"], "pace" => "tending", "plan" => "off"},
    "studio" => %{"access" => ["code"], "pace" => "together", "plan" => "off"}
  }

  @settings ~w(access pace plan)

  def access_values, do: @access_values
  def paces, do: @paces
  def plans, do: @plans
  def setting_names, do: @settings
  def presets, do: @presets
  # shortcut ids, kept as stored legacy values
  def preset_names, do: ~w(build research ops studio)

  @doc "Allowed values of one setting (`\"access\"` is multi-valued)."
  def values("access"), do: @access_values
  def values("pace"), do: @paces
  def values("plan"), do: @plans
  def values(_), do: []

  @doc "The settings of a preset (a legacy mode name), or nil."
  def preset(name) when is_binary(name), do: Map.get(@presets, name)
  def preset(_), do: nil

  @doc "The preset a settings map equals (name), or nil when it is a custom mix."
  def preset_of(%{} = s) do
    s = normalize(s)
    Enum.find_value(@presets, fn {n, p} -> if p == s, do: n end)
  end

  def preset_of(_), do: nil

  @doc """
  The prompt family of settings (which role texts and child-role rules apply): Pace together is
  `studio`, else `code` in Access is `build`, else `jobs` or `data` is `ops`, else `research`. For
  the four presets it equals the preset name. Internal (file layout, templates), never shown to Lili.
  """
  def family(%{} = s) do
    s = normalize(s)

    cond do
      s["pace"] == "together" -> "studio"
      "code" in s["access"] -> "build"
      Enum.any?(s["access"], &(&1 in ["jobs", "data"])) -> "ops"
      true -> "research"
    end
  end

  def family(_), do: "research"

  @doc "The family of a session row (stored settings, else the legacy mode preset plus granted access)."
  def family_of_row(row), do: family(of_row(row))

  @doc """
  The family a session was launched with: its stored settings, else its (spawn) mode preset. Unlike
  `family_of_row/1` it ignores the access declared later, so role defaults, worktree and studio
  decisions do not flip when access is edited.
  """
  def launch_family(row) when is_map(row) do
    case stored(row) do
      nil -> family_of_mode(row["mode"] || get_in(row, ["spawn", "mode"]))
      s -> family(normalize(s, preset(row["mode"] || get_in(row, ["spawn", "mode"])) || %{}))
    end
  end

  def launch_family(_), do: "research"

  @doc "The family a legacy mode name stands for (a preset name); unknown and nil are `research`."
  def family_of_mode(mode), do: family(preset(mode) || @presets["research"])

  @doc "The projection format of settings: Pace together is `live`, code with plan first `gated`, else `async`."
  def format(%{} = s) do
    s = normalize(s)

    cond do
      s["pace"] == "together" -> "live"
      "code" in s["access"] and s["plan"] == "first" -> "gated"
      true -> "async"
    end
  end

  def format(_), do: "async"

  @doc "The legacy `mode` value stored for settings: the preset they equal, else their family."
  def mode_of(%{} = s), do: preset_of(s) || family(s)

  @doc "True when a session row (or a settings map) works live with Lili (Pace together)."
  def together?(%{"mode" => _} = row), do: of_row(row)["pace"] == "together"
  def together?(%{"settings" => _} = row), do: of_row(row)["pace"] == "together"
  def together?(%{} = s), do: normalize(s)["pace"] == "together"
  def together?(_), do: false

  @doc "Normalise to `%{access: sorted list, pace, plan}` (string keys); missing parts come from `base`."
  def normalize(%{} = s, base \\ %{}) do
    s = stringify(s)
    base = stringify(base)

    %{
      "access" => access_list(s["access"] || base["access"]),
      "pace" => pick(s["pace"], @paces, base["pace"], "solo"),
      "plan" => pick(s["plan"], @plans, base["plan"], "off")
    }
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_), do: %{}

  defp pick(v, allowed, fallback, default) do
    cond do
      v in allowed -> v
      fallback in allowed -> fallback
      true -> default
    end
  end

  @doc "A sorted, de-duplicated access list from a list or comma/space separated string; `read` when empty."
  def access_list(v) do
    list =
      case v do
        l when is_list(l) -> l
        b when is_binary(b) -> String.split(b, ~r/[\s,+]+/, trim: true)
        _ -> []
      end
      |> Enum.map(&to_string/1)
      |> Enum.filter(&(&1 in @access_values))
      |> Enum.uniq()

    case list -- ["read"] do
      [] -> ["read"]
      rest -> Enum.sort_by(rest, &Enum.find_index(@access_values, fn x -> x == &1 end))
    end
  end

  @doc "Validate one change: `{:ok, value}` (normalised) or `{:error, reason}`."
  def check("access", v) do
    list =
      case v do
        l when is_list(l) -> Enum.map(l, &to_string/1)
        b when is_binary(b) -> String.split(b, ~r/[\s,+]+/, trim: true)
        _ -> :bad
      end

    cond do
      list == :bad -> {:error, "access must be a list of #{Enum.join(@access_values, " | ")}"}
      (bad = Enum.reject(list, &(&1 in @access_values))) != [] -> {:error, "unknown access #{Enum.join(bad, ", ")}"}
      true -> {:ok, access_list(list)}
    end
  end

  def check("pace", v) when v in @paces, do: {:ok, v}
  def check("pace", _), do: {:error, "pace must be one of #{Enum.join(@paces, " | ")}"}
  def check("plan", v) when v in @plans, do: {:ok, v}
  def check("plan", _), do: {:error, "plan must be one of #{Enum.join(@plans, " | ")}"}
  def check(name, _), do: {:error, "unknown setting #{inspect(name)}"}

  # ---------------------------------------------------------------- access <-> declared access

  @doc "The access tags a declared access (the session's `access` map) grants."
  def access_of_declared(acc) do
    acc = stringify(acc)
    write = List.wrap(acc["write"]) |> Enum.reject(&(&1 in [nil, false, ""]))

    tags =
      [
        if(acc["commit"] == true or (write != [] and write != [true]), do: "code"),
        if(acc["jobs"] == true or List.wrap(acc["job_hosts"]) != [], do: "jobs"),
        if(List.wrap(acc["data_write"]) != [], do: "data")
      ]
      |> Enum.reject(&is_nil/1)

    access_list(tags)
  end

  @doc """
  The settings of a session row.

  Without stored `"settings"` (every session started before they existed) the mode preset is used
  plus any access already granted on top (a research session granted a commit shows `code`, an ops
  session shows `jobs + data` even before data paths were listed).

  With stored settings, Pace and Plan are the stored values. `code` and `jobs` always follow the
  declared access (they are real sandbox flags, so a narrowing done in the access editor shows at
  once); `data` shows when data paths are declared or the stored list says `data`.
  """
  def of_row(row) when is_map(row) do
    stored = stored(row)
    declared = declared_access(row)
    preset = preset(row["mode"]) || @presets["research"]
    granted = if declared, do: access_of_declared(declared), else: []

    case stored do
      nil ->
        Map.put(preset, "access", access_list(preset["access"] ++ granted))

      s ->
        base = normalize(s, preset)
        keep = if "data" in base["access"], do: ["data"], else: []

        access =
          if declared, do: access_list(granted ++ keep), else: base["access"]

        Map.put(base, "access", access)
    end
  end

  def of_row(_), do: normalize(%{})

  defp stored(row) do
    case row["settings"] do
      %{} = m when map_size(m) > 0 ->
        m

      b when is_binary(b) and b != "" ->
        case JSON.decode(b) do
          {:ok, %{} = m} when map_size(m) > 0 -> m
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp declared_access(row) do
    case row["access"] do
      %{} = m when map_size(m) > 0 ->
        m

      b when is_binary(b) and b != "" ->
        case JSON.decode(b) do
          {:ok, %{} = m} when map_size(m) > 0 -> m
          _ -> nil
        end

      _ ->
        nil
    end
  end

  @doc """
  The declared access after setting the Access tags to `tags`: `code` sets `commit`, `jobs` sets
  `jobs` (and clears `job_hosts` when removed), `data` keeps the data paths (restoring a stashed list,
  stashing it when removed). Everything else in the declared access is kept.
  """
  def apply_access(declared, tags, stash \\ %{}) do
    tags = access_list(tags)
    acc = Map.merge(@blank_access, stringify(declared))

    acc =
      acc
      |> Map.put("commit", "code" in tags)
      |> then(fn a -> if "code" in tags, do: a, else: Map.put(a, "write", []) end)
      |> Map.put("jobs", "jobs" in tags)
      |> then(fn a -> if "jobs" in tags, do: a, else: Map.put(a, "job_hosts", []) end)

    cond do
      "data" in tags and List.wrap(acc["data_write"]) == [] and List.wrap(stash["data_write"]) != [] ->
        Map.put(acc, "data_write", List.wrap(stash["data_write"]))

      "data" in tags ->
        acc

      true ->
        Map.put(acc, "data_write", [])
    end
  end

  @doc "The data paths to stash when `tags` drop `data` from `declared`."
  def data_stash(declared, tags) do
    d = List.wrap(stringify(declared)["data_write"])
    if "data" in access_list(tags) or d == [], do: %{}, else: %{"data_write" => d}
  end

  # ---------------------------------------------------------------- prompt blocks

  @doc "Prompt block ids (`settings/access/code`, ...) for settings, in a fixed order."
  def block_ids(%{} = s) do
    s = normalize(s)

    for(t <- s["access"], do: "settings/access/" <> t) ++
      ["settings/pace/" <> s["pace"], "settings/plan/" <> s["plan"]]
  end

  @doc "The block id of one setting value."
  def block_id("access", v), do: "settings/access/" <> v
  def block_id("pace", v), do: "settings/pace/" <> v
  def block_id("plan", v), do: "settings/plan/" <> v

  # ---------------------------------------------------------------- display

  @doc "One line for the three settings of a map: `code · solo · plan first`."
  def summary(%{} = s) do
    s = normalize(s)
    "#{label("access", s["access"])} · #{s["pace"]} · plan #{s["plan"]}"
  end

  @doc "Descriptive name of a shortcut (legacy preset id): its three settings, never the legacy word."
  def preset_label(name) do
    case preset(name) do
      nil -> to_string(name)
      s -> summary(s)
    end
  end

  @doc "Short chip text of a setting."
  def label("access", tags), do: tags |> access_list() |> Enum.join(" + ")
  def label(_, v), do: to_string(v)

  @doc "What a value means, one plain sentence (chip tooltips, change messages)."
  def meaning("access", "read"), do: "read only"
  def meaning("access", "code"), do: "may edit and commit in its worktree"
  def meaning("access", "jobs"), do: "may submit jobs"
  def meaning("access", "data"), do: "may write the data paths listed for it"
  def meaning("pace", "together"), do: "short turns, one version at a time, waits for Lili"
  def meaning("pace", "solo"), do: "works through the task and reports at the end"
  def meaning("pace", "tending"), do: "submits, sets a watch, ends the turn, wakes on job events"
  def meaning("plan", "first"), do: "submits a plan and waits for approval before editing"
  def meaning("plan", "off"), do: "no plan step"
  def meaning(_, _), do: ""
end
