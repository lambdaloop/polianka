defmodule Polianka.Pages.Reconciler do
  @moduledoc """
  Owner of the `page` record (lane L, spec c15) in a topic node: wanted `%{"serve" => "home"}` says the topic's
  pages are served by its home; this reconciler answers with what the home has: the address its pages are
  served at and the view seq (`Polianka.Pages.Views`).

      wanted  page/<topic>  %{"serve" => "home"}                   (deciders lili, hub)
      seen    page/<topic>  %{"address" => url, "views_seq" => n}  (owner node:<topic>)

  The hub redirects a page request to `address` only when the `page` switch is `"new"` and the seen half is
  caught up and `"ok"` (`PoliankaWeb.HomeRedirect`). A home with no view tables or no address answers
  `"error"` with the reason, so the hub keeps serving the page itself.

  State (from `Polianka.Records.Runners`, or a test): `%{store: store, address: url | (-> url | nil)}`; the
  address defaults to `config :polianka, :page_address`, else the running endpoint's url.
  """
  use Polianka.Records.Reconciler

  alias Polianka.Pages.Views
  alias Polianka.Records.Record

  @impl true
  def fetch({"page", _tid}, state) do
    st = store(state)

    with true <- Views.present?(st) || {:error, "view tables missing"},
         {:ok, seq} <- Views.seq(st) do
      {:ok, %{"address" => address(state), "views_seq" => seq}}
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

  defp store(%{store: s}) when s != nil, do: s
  defp store(_), do: Polianka.Pages.PageCursor.store()

  defp address(%{address: f}) when is_function(f, 0), do: f.()
  defp address(%{address: a}) when is_binary(a), do: a
  defp address(_), do: default_address()

  @doc "The address this node serves pages at, or nil when it runs no endpoint."
  def default_address do
    Application.get_env(:polianka, :page_address) || endpoint_url()
  end

  defp endpoint_url do
    if Process.whereis(PoliankaWeb.Endpoint), do: PoliankaWeb.Endpoint.url()
  catch
    _, _ -> nil
  end
end
