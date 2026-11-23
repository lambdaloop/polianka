defmodule Polianka.Pi.Child do
  @moduledoc """
  What a launched pi host gets besides its session (port of TS ext/host/packages.ts,
  root side): extension flags, project trust, and its environment.

  Launch map keys (all optional, read with `Map.get` so older launch maps work):
  `:extensions` (paths, `--extension`), `:user` (user config map, its
  `"child_extensions"` are added to `:extensions`), `:no_extensions` (the user's
  own pi runs `-ne`), `:project_trusted` (boolean, else the host asks pi's trust
  store), `:mode` (for a per-mode `"child_cache_retention"`).

  Env: herdr's pi hooks variables are dropped (they would report the child against
  the user's terminal pane) and `PI_CACHE_RETENTION` follows
  `"child_cache_retention"` (`"short"` default: children are re-read every few
  seconds, the 1-hour cache's 2x write price buys nothing; `"long"`; `"inherit"`).
  """

  @env_drop ~w(HERDR_ENV HERDR_SOCKET_PATH HERDR_PANE_ID)
  @retentions ~w(short long inherit)

  @doc "Host flags for a launch map."
  @spec args(map) :: [String.t()]
  def args(launch) do
    user = Map.get(launch, :user) || %{}

    exts =
      (List.wrap(Map.get(launch, :extensions)) ++ List.wrap(user["child_extensions"]))
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    Enum.flat_map(exts, &["--extension", &1]) ++
      if(Map.get(launch, :no_extensions), do: ["--no-extensions"], else: []) ++
      case Map.get(launch, :project_trusted) do
        true -> ["--project-trusted", "yes"]
        false -> ["--project-trusted", "no"]
        _ -> []
      end
  end

  @doc "The cache retention for a user config and mode (`\"short\"` | `\"long\"` | `\"inherit\"`)."
  @spec cache_retention(map | nil, String.t() | atom | nil) :: String.t()
  def cache_retention(user, mode \\ nil) do
    case (user || %{})["child_cache_retention"] do
      r when r in @retentions ->
        r

      %{} = per ->
        m = mode && to_string(mode)
        Enum.find([m && per[m], per["default"]], "short", &(&1 in @retentions))

      _ ->
        "short"
    end
  end

  @doc """
  Env entries for `Port.open` on top of the inherited env: `{k, false}` unsets.
  `launch_env` (the launch map's own `:env`) wins over everything here.
  """
  @spec env(map, [{String.t(), String.t() | false}]) :: [{String.t(), String.t() | false}]
  def env(launch, launch_env \\ []) do
    retention =
      case cache_retention(Map.get(launch, :user), Map.get(launch, :mode)) do
        "short" -> [{"PI_CACHE_RETENTION", false}]
        "long" -> [{"PI_CACHE_RETENTION", "long"}]
        "inherit" -> []
      end

    own = MapSet.new(launch_env, fn {k, _} -> to_string(k) end)
    base = Enum.map(@env_drop, &{&1, false}) ++ retention ++ bound(Map.get(launch, :root) || Map.get(launch, :cd))
    Enum.reject(base, fn {k, _} -> k in own end) ++ launch_env
  end

  # B34 (TS fa2e340): git stops at the project root and the loader skips context above it.
  defp bound(root) when is_binary(root) and root != "" do
    r = Path.expand(root)
    [{"GIT_CEILING_DIRECTORIES", Path.dirname(r)}, {"POLIANKA_PROJECT_ROOT", r}]
  end

  defp bound(_), do: []
end
