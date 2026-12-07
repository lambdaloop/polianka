defmodule PoliankaWeb.RouteSmokeTest do
  @moduledoc """
  Every route of PoliankaWeb.Router (taken from Phoenix.Router.routes/1, not a hand list) is requested
  for a seeded topic, logged in. LiveViews are mounted with live/2. A route whose params the seed cannot
  fill fails with "add seed for :param".
  """
  use ExUnit.Case, async: false
  @moduletag :smoke
  @moduletag timeout: 120_000

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias PoliankaWeb.Fixtures

  @endpoint PoliankaWeb.Endpoint

  # routes that are not plain pages: forwarded sub-router, websocket-only or an external dashboard
  @skip_forward ["/ext"]
  # LiveDashboard (library) routes
  @skip_prefix "/dashboard"

  setup_all do
    PoliankaWeb.PagesTestEndpoint.ensure()
    Fixtures.start_core()
    ids = Fixtures.seed_topic()
    sha = String.duplicate("ab", 32)

    params = %{
      "tid" => ids.topic,
      "topic" => ids.topic,
      "nid" => ids.child,
      "sid" => ids.child,
      "aid" => ids.ask,
      "rid" => ids.result,
      "sha" => sha,
      "hash" => sha,
      "run" => "run1",
      "run_id" => "run1",
      "doc" => "spec",
      "eid" => "e1",
      "code" => "ABCD-1234",
      "uid" => sha,
      "alias" => "nohost",
      "kind" => "thumb",
      "fun" => "node"
    }

    {:ok, ids: ids, params: params}
  end

  defp fill(path, params) do
    Regex.replace(~r/[:*]([a-z_0-9]+)/, path, fn _, name ->
      Map.get(params, name) || flunk("route #{path}: add seed for :#{name}")
    end)
  end

  defp logged_in, do: build_conn() |> Plug.Test.init_test_session(%{"user" => "lili"})

  defp routes do
    for r <- Phoenix.Router.routes(PoliankaWeb.Router),
        r.path not in @skip_forward,
        not String.starts_with?(r.path, @skip_prefix),
        r.verb != :*,
        do: r
  end

  test "the router has routes to smoke (guards against the list going empty)" do
    assert length(routes()) >= 80
  end

  @route_pin Path.expand("snapshots/routes.txt", __DIR__)
  @external_resource @route_pin

  test "the router's route list equals the pinned list (a removed route fails here)" do
    now =
      for(r <- Phoenix.Router.routes(PoliankaWeb.Router), do: "#{r.verb |> to_string() |> String.upcase()} #{r.path}")
      |> Enum.uniq()
      |> Enum.sort()

    if System.get_env("UPDATE_GOLDEN") in ["1", "true"] do
      File.mkdir_p!(Path.dirname(@route_pin))
      File.write!(@route_pin, Enum.join(now, "\n") <> "\n")
    end

    pinned = @route_pin |> File.read!() |> String.split("\n", trim: true)
    assert now -- pinned == [], "routes added (UPDATE_GOLDEN=1 to pin): #{inspect(now -- pinned)}"
    assert pinned -- now == [], "routes removed: #{inspect(pinned -- now)}"
  end

  test "every route answers without a crash", %{params: params} do
    failures =
      for r <- routes(), reduce: [] do
        acc ->
          path = fill(r.path, params)

          result =
            try do
              probe(r, path)
            rescue
              e -> {:crash, Exception.format(:error, e, __STACKTRACE__) |> String.slice(0, 400)}
            catch
              kind, why -> {:crash, "#{kind}: #{inspect(why) |> String.slice(0, 300)}"}
            end

          case result do
            :ok -> acc
            bad -> [{r.verb, r.path, bad} | acc]
          end
      end

    assert failures == [], "routes that failed:\n" <> Enum.map_join(Enum.reverse(failures), "\n", &inspect/1)
  end

  defp probe(%{metadata: %{phoenix_live_view: _}, verb: :get}, path) do
    case live(logged_in(), path) do
      {:ok, _view, html} when is_binary(html) -> :ok
      {:error, {:redirect, _}} -> :ok
      {:error, {:live_redirect, _}} -> :ok
      {:error, {:redirect, _, _}} -> :ok
      other -> {:live, inspect(other) |> String.slice(0, 300)}
    end
  end

  defp probe(%{verb: verb}, path) do
    conn = dispatch(logged_in(), @endpoint, verb, path, %{})

    if conn.status in (extra_ok(path) ++ [200, 201, 204, 301, 302, 303, 400, 401, 403, 404, 405, 409, 413, 415, 422]),
      do: :ok,
      else: {:status, conn.status}
  end

  # search has no index in the test core: 503 is its documented answer
  defp extra_ok("/api/search"), do: [503]
  defp extra_ok(_), do: []
end
