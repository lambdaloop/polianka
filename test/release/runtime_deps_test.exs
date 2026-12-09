defmodule Polianka.Release.RuntimeDepsTest do
  @moduledoc """
  A release starts only the applications `:polianka` declares (and theirs). A module that `lib/` calls but whose
  application is not in that closure loads fine in dev and test (credo, sobelow, mox bring `Jason`, `Mix`, ...) and
  then raises `UndefinedFunctionError` in production. This reads the remote calls out of every compiled `lib/` module
  and fails on each one whose target is outside the runtime closure.
  """
  use ExUnit.Case, async: true

  # applications a release always has
  @base [:kernel, :stdlib, :elixir, :logger, :compiler, :erts]
  # mix tasks and dev tooling only run under mix
  # `Config.put_test/2` (a test hook) calls `ExUnit.Callbacks.on_exit/1`; nothing in production calls it
  @test_hooks [{ExUnit.Callbacks, Polianka.Config}]
  @mix_only ~r/^Elixir\.(Mix\.Tasks\.|Polianka\.Lint|Polianka\.LandCheck)/

  test "every remote call in lib/ lands in an application the release starts" do
    closure = closure([:polianka], MapSet.new(@base), non_prod())

    modules =
      Application.spec(:polianka, :modules)
      |> Enum.filter(&shipped?/1)
      |> Enum.reject(&(Atom.to_string(&1) =~ @mix_only))

    # guard: an empty module list would pass the check without testing anything
    assert length(modules) > 50, "only #{length(modules)} lib/ modules found; the source filter is wrong"

    offenders =
      for mod <- modules,
          {callee, _f, _a} <- imports(mod),
          app = app_of(callee),
          app not in closure,
          {callee, mod} not in @test_hooks,
          uniq: true,
          do: {inspect(callee), app, inspect(mod)}

    assert offenders == [], """
    modules called from lib/ that a release does not start (callee, its application, caller):
    #{Enum.map_join(offenders, "\n", &inspect/1)}
    Add the dependency to mix.exs (without `only:`/`runtime: false`) or use the stdlib (`JSON`, `:crypto`, ...).
    """
  end

  # only modules compiled from lib/ ship: test/support (and the Mox mocks defined there, which have no source file
  # under lib/) exist in the test env only
  defp shipped?(mod) do
    case mod.module_info(:compile)[:source] do
      src when is_list(src) -> Path.expand(List.to_string(src)) |> String.starts_with?(Path.expand("lib") <> "/")
      _ -> false
    end
  end

  # Direct deps a release never ships: `only:` without :prod, or `runtime: false`. The test env's app specs list them
  # (mox, stream_data, lazy_html, ...) and whatever they pull in (Jason), so walking them would count a module
  # that production does not have as shipped.
  defp non_prod do
    (Mix.Project.config()[:deps] || [])
    |> Enum.flat_map(fn
      {name, opts} when is_list(opts) -> [{name, opts}]
      {name, _req, opts} when is_list(opts) -> [{name, opts}]
      _ -> []
    end)
    |> Enum.filter(fn {_name, opts} -> non_prod?(opts) end)
    |> MapSet.new(fn {name, _opts} -> name end)
  end

  defp non_prod?(opts) do
    opts[:runtime] == false or (opts[:only] != nil and :prod not in List.wrap(opts[:only]))
  end

  defp closure([], seen, _skip), do: seen

  defp closure([app | rest], seen, skip) do
    if app != :polianka and (MapSet.member?(seen, app) or MapSet.member?(skip, app)) do
      closure(rest, seen, skip)
    else
      Application.load(app)
      # an optional dep is started only when something else in the release needs it (phoenix lists jason as optional)
      optional = Application.spec(app, :optional_applications) || []

      deps =
        ((Application.spec(app, :applications) || []) -- optional) ++
          (Application.spec(app, :included_applications) || [])

      closure(deps ++ rest, MapSet.put(seen, app), skip)
    end
  end

  defp imports(mod) do
    case :code.which(mod) do
      path when is_list(path) ->
        {:ok, {_, [imports: imports]}} = :beam_lib.chunks(path, [:imports])
        imports

      _ ->
        []
    end
  end

  # the application a callee module belongs to, :missing when no module of that name exists at all
  defp app_of(callee) do
    case :code.which(callee) do
      :non_existing ->
        :missing

      :preloaded ->
        nil

      _ ->
        case :application.get_application(callee) do
          {:ok, app} -> app
          _ -> nil
        end
    end
  end
end
