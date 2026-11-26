defmodule PoliankaWeb.StartCardController do
  @moduledoc """
  The Start / access-request card popup (TS feed.js `#plk-pop` + `_access_card.html`).

    * `GET /frag/start/:aid?node=…|topic=…` : the popup fragment (`PoliankaWeb.Components.StartCard.popup/1`).
    * `POST /frag/start/:aid/answer` (`option`, `sha`, `node`/`topic`) : answers the ask through
      `PoliankaWeb.Actions.answer_ask/3`; JSON `{ok: true, cmd}` or `{ok: false, error}`.
  Both sit behind the `:login_required` pipeline.
  """
  use Phoenix.Controller, formats: [:html, :json]
  import Plug.Conn
  alias PoliankaWeb.Components.StartCard

  def show(conn, %{"aid" => aid} = p) do
    case StartCard.load(aid, where(p)) do
      {:ok, v} ->
        html = Phoenix.HTML.Safe.to_iodata(StartCard.popup(%{v: v, __changed__: nil}))

        conn
        |> put_resp_content_type("text/html")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, html)

      {:error, :not_access} ->
        send_resp(conn, 422, "not an access card")

      {:error, _} ->
        send_resp(conn, 404, "not found")
    end
  end

  @options ~w(start cancel allow deny)
  def answer(conn, %{"aid" => aid, "option" => o} = p) when o in @options do
    ans = %{"option" => o, "sha" => if(o == "start", do: p["sha"])}

    case PoliankaWeb.Actions.answer_ask(aid, ans, where(p) ++ [idem_key: "start-pop:#{aid}:#{o}"]) do
      {:ok, cmd} -> json(conn, %{ok: true, cmd: cmd})
      {:error, e} -> conn |> put_status(409) |> json(%{ok: false, error: inspect(e)})
    end
  end

  def answer(conn, _),
    do: conn |> put_status(400) |> json(%{ok: false, error: "option must be one of start, cancel, allow, deny"})

  defp where(p) do
    Enum.flat_map([node: p["node"], topic: p["topic"]], fn {k, v} ->
      if is_binary(v) and v != "", do: [{k, v}], else: []
    end)
  end
end
