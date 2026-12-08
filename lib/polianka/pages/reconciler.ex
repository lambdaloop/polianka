defmodule Polianka.Pages.Reconciler do
  @moduledoc """
  Owner of the `page` record (lane L, spec c15) in a topic node: wanted `%{"serve" => "home"}` says the topic's
  pages are served by its home; this reconciler answers with what the home has: the address its pages are
  served at and the view seq (`Polianka.Pages.Views`).

      wanted  page/<topic>  %{"serve" => "home"}                   (deciders lili, hub)
      seen    page/<topic>  %{"address" => url, "views_seq" => n}  (owner node:<topic>)

  The hub redirects a page request to `address` only when the seen half is
  caught up and `"ok"` (`PoliankaWeb.HomeRedirect`). A home with no view tables or no address answers
  `"error"` with the reason, so the hub keeps serving the page itself.

  State (from `Polianka.Records.Runners`, or a test): `%{store: store, address: url | (-> url | nil)}`; the
  address defaults to `config :polianka, :page_address`, else the running endpoint's url.
  """
  use Polianka.Records.Reconciler

  alias Polianka.Pages.Views
  alias Polianka.Records.{Monitors, Record}

  @impl true
  def fetch({"page", _tid}, state) do
    st = store(state)

    with true <- Views.present?(st) || {:error, "view tables missing"},
         {:ok, seq} <- Views.seq(st) do
      no_hole(st)
      a = address(state)
      data = %{"address" => a, "views_seq" => seq}
      # a machine's pages endpoint serves session pages and the topic page (`/t/:tid`, its overview); the other
      # topic pages stay on the hub (`PoliankaWeb.HomeRedirect`). A machine on an older release says "sessions"
      {:ok, if(is_binary(a) and a == machine_url(), do: Map.put(data, "scope", "topic"), else: data)}
    else
      {:error, r} when is_binary(r) -> {:error, r}
      {:error, r} -> {:error, "store: " <> inspect(r)}
    end
  end

  @impl true
  def reconcile(%{wanted: %Record{} = w}, actual, _state) do
    cond do
      Record.ending?(w) -> {:seen, "gone", "page no longer served by home", %{}}
      match?({:error, _}, actual) -> actual
      not match?({:ok, %{"address" => a}} when is_binary(a), actual) -> {:error, "home has no page address"}
      true -> {:ok, "serving", elem(actual, 1)}
    end
  end

  def reconcile(_item, _actual, _state), do: :unchanged

  # DisplayNoHole holds by construction (the view rows are written by triggers in the entity's transaction,
  # `Polianka.Pages.Views`); the count read here is the live check, a hole is a breach
  defp no_hole(st) do
    Monitors.watch(["DisplayNoHole"])

    case Polianka.Pages.Checks.view_holes(st) do
      0 -> :ok
      n -> Monitors.breach("DisplayNoHole", nil, %{holes: inspect(n)})
    end
  end

  defp store(%{store: s}) when s != nil, do: s
  defp store(_), do: Polianka.Pages.PageCursor.store()

  defp address(%{address: f}) when is_function(f, 0), do: f.()
  defp address(%{address: a}) when is_binary(a), do: a
  defp address(_), do: default_address()

  @doc """
  The address this topic's pages are served at, or nil: `config :page_address`, else the url the machine agent's
  pages endpoint wrote next to the topics while it is fresh (`Polianka.Machine.Pages.published/1`, lane L2), else
  this node's own endpoint.
  """
  def default_address do
    Polianka.Config.get(:page_address) || machine_url() || endpoint_url()
  end

  defp machine_url do
    with dir when is_binary(dir) <- Polianka.TopicNode.Boot.config()[:topics_dir],
         do: Polianka.Machine.Pages.published(dir)
  catch
    kind, reason -> Polianka.Safe.fallback(:reconciler_machine_url, kind, reason, nil)
  end

  defp endpoint_url do
    if Process.whereis(PoliankaWeb.Endpoint), do: PoliankaWeb.Endpoint.url()
  catch
    kind, reason -> Polianka.Safe.fallback(:reconciler_endpoint_url, kind, reason, nil)
  end
end
