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
    closure = closure([:polianka], MapSet.new(@base))

    modules =
      Application.spec(:polianka, :modules)
      |> Enum.reject(&(Atom.to_string(&1) =~ @mix_only or test_support?(&1)))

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

  # test/support modules are compiled with lib/ in the test env only
  defp test_support?(mod) do
    case mod.module_info(:compile)[:source] do
      src when is_list(src) -> List.to_string(src) =~ "/test/"
      _ -> false
    end
  end

  defp closure([], seen), do: seen

  defp closure([app | rest], seen) do
    if MapSet.member?(seen, app) and app != :polianka do
      closure(rest, seen)
    else
      Application.load(app)
      deps = (Application.spec(app, :applications) || []) ++ (Application.spec(app, :included_applications) || [])
      closure(deps ++ rest, MapSet.put(seen, app))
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
