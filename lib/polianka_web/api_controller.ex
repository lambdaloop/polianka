defmodule PoliankaWeb.ApiController do
  @moduledoc """
  JSON API for scripts and the PWA (hub /api parity, rows 6, 137, 142). Session-authed (same as the pages).

  GET /api/tree, /api/topics: topic summaries. GET /api/topics/:tid: topic + sessions. GET /api/topics/:tid/feed?before=&limit=,
  /api/topics/:tid/asks?state=, /api/inbox (open asks across topics). GET /api/nodes/:nid, /api/nodes/:nid/transcript?before=&limit=,
  /api/nodes/:nid/access_timeline (access request, card, answer, applied, bound, first EROFS),
  /n/:nid/report.json. GET/POST /api/hosts, DELETE /api/hosts/:alias (workstation tokens).
  """
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn
  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.HomeLive.Pages

  def topics(conn, _), do: reply(conn, Pages.read(:topics, []))
  def topic(conn, %{"tid" => tid}), do: reply(conn, Pages.read(:topic, [tid]))

  def feed(conn, %{"tid" => tid} = p),
    do: reply(conn, Pages.read(:feed, [tid, [before: p["before"], limit: int(p["limit"], 50, 500)]]))

  def asks(conn, %{"tid" => tid} = p), do: reply(conn, Pages.read(:asks, [tid, opt(state: p["state"])]))

  def inbox(conn, _) do
    with {:ok, topics} <- Pages.read(:topics, []) do
      asks =
        topics
        |> Enum.flat_map(fn t ->
          tid = Data.g(t, :id)

          case Pages.read(:asks, [tid, [state: "open"]]) do
            {:ok, l} -> Enum.map(l, &Map.put(&1, "topic", &1["topic"] || tid))
            _ -> []
          end
        end)

      json(conn, %{asks: asks})
    else
      err -> reply(conn, err)
    end
  end

  def node(conn, %{"nid" => nid}), do: reply(conn, Pages.read(:node, [nid]))

  def transcript(conn, %{"nid" => nid} = p),
    do: reply(conn, Pages.read(:transcript, [nid, opt(before: num(p["before"]), limit: int(p["limit"], 100, 500))]))

  def access_timeline(conn, %{"nid" => nid}), do: reply(conn, Pages.read(:access_timeline, [nid]))

  def report(conn, %{"nid" => nid}) do
    case Pages.read(:report, [nid]) do
      {:ok, rep} ->
        conn
        |> put_resp_header("content-disposition", ~s(attachment; filename="report-#{nid}.json"))
        |> json(rep)

      err ->
        reply(conn, err)
    end
  end

  def hosts(conn, _), do: reply(conn, Pages.read(:workstations, []))

  def add_host(conn, p) do
    if json_body?(conn),
      do: do_add_host(conn, p),
      else: conn |> put_status(415) |> json(%{error: "send application/json"})
  end

  def delete_host(conn, %{"alias" => a}) do
    if json_body?(conn) or get_req_header(conn, "x-requested-with") != [],
      do: reply(conn, Pages.action(:revoke_workstation, [a])),
      else: conn |> put_status(415) |> json(%{error: "send application/json or X-Requested-With"})
  end

  # no CSRF token on these routes: a cross-site form cannot send a JSON body or a custom header without a CORS preflight
  defp json_body?(conn),
    do: Enum.any?(get_req_header(conn, "content-type"), &String.starts_with?(&1, "application/json"))

  defp do_add_host(conn, %{"alias" => a}) when is_binary(a) and a != "" do
    case Pages.action(:add_workstation, [a]) do
      {:ok, tok} -> conn |> put_status(201) |> json(%{alias: String.trim(a), token: tok})
      {:error, msg} when is_binary(msg) -> conn |> put_status(400) |> json(%{error: msg})
      err -> reply(conn, err)
    end
  end

  defp do_add_host(conn, _), do: conn |> put_status(400) |> json(%{error: "alias required"})

  def recovery_latest(conn, %{"tid" => tid}), do: reply(conn, Pages.action(:recovery_latest, [tid, []]))

  def recovery_apply(conn, %{"tid" => tid} = p),
    do:
      reply(
        conn,
        Pages.action(:recovery_apply, [tid, to_string(p["kind"]), to_string(p["ref"]), [idem_key: Pages.idem_key()]])
      )

  def recovery_row(conn, %{"nid" => nid} = p),
    do: reply(conn, Pages.action(:recovery_row, [nid, to_string(p["action"]), [idem_key: Pages.idem_key()]]))

  def delete_session(conn, %{"nid" => nid}), do: reply(conn, Pages.action(:delete_session, [nid, []]))

  defp reply(conn, {:ok, v}), do: json(conn, v)
  defp reply(conn, {:error, :not_found}), do: conn |> put_status(404) |> json(%{error: "not_found"})
  defp reply(conn, {:error, {:bad_arg, d}}), do: conn |> put_status(400) |> json(%{error: d})

  defp reply(conn, {:error, why}) when why in [:manager_cannot_delete, :not_archived, :live_session],
    do: conn |> put_status(409) |> json(%{error: to_string(why)})

  defp reply(conn, {:error, why}), do: conn |> put_status(503) |> json(%{error: Pages.format_err(why)})

  defp opt(kw), do: Enum.reject(kw, fn {_, v} -> v in [nil, ""] end)

  defp int(v, d, max) do
    case Integer.parse(to_string(v || "")) do
      {n, _} when n > 0 -> min(n, max)
      _ -> d
    end
  end

  defp num(nil), do: nil

  defp num(v) do
    case Float.parse(to_string(v)) do
      {f, ""} -> if f == trunc(f), do: trunc(f), else: f
      {f, _} -> f
      :error -> nil
    end
  end
end
