defmodule PoliankaWeb.SpecCardController do
  @moduledoc """
  The build-spec approval card popup (`PoliankaWeb.Components.SpecCard`), opened by `priv/static/start_card.js`.

    * `GET /frag/spec/:aid?node=…|topic=…` : the popup fragment.
    * `POST /frag/spec/:aid/answer` (`option` approve|reject, `node`/`topic`) : answers the ask like the
      card's own buttons (`PoliankaWeb.Actions.answer_ask/3`); JSON `{ok: true, cmd}` or `{ok: false, error}`.
  """
  use Phoenix.Controller, formats: [:html, :json]
  import Plug.Conn
  alias PoliankaWeb.Components.SpecCard

  def show(conn, %{"aid" => aid} = p) do
    case SpecCard.load(aid, where(p)) do
      {:ok, v} ->
        html = Phoenix.HTML.Safe.to_iodata(SpecCard.popup(%{v: v, __changed__: nil}))

        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, html)

      {:error, :not_spec} ->
        send_resp(conn, 422, "not a build spec card")

      {:error, _} ->
        send_resp(conn, 404, "not found")
    end
  end

  @options ~w(approve reject)
  def answer(conn, %{"aid" => aid, "option" => o} = p) when o in @options do
    case PoliankaWeb.Actions.answer_ask(aid, o, where(p) ++ [idem_key: "spec-pop:#{aid}:#{o}"]) do
      {:ok, cmd} -> json(conn, %{ok: true, cmd: cmd})
      {:error, e} -> conn |> put_status(409) |> json(%{ok: false, error: inspect(e)})
    end
  end

  def answer(conn, _), do: conn |> put_status(400) |> json(%{ok: false, error: "option must be approve or reject"})

  defp where(p) do
    Enum.flat_map([node: p["node"], topic: p["topic"]], fn {k, v} ->
      if is_binary(v) and v != "", do: [{k, v}], else: []
    end)
  end
end
