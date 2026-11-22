defmodule PoliankaWeb.ExtHttp.Controller do
  @moduledoc """
  `/ext/*` HTTP routes for TS roots and the pi TUI (TS hub web/pair.py, archive.py, complete.py,
  rename.py, routes.py `ext_blob` / `ext_eval_upload`). Same request and response shapes as the TS hub.

  Auth: `/ext/pair/start|poll` are public (the poll secret binds a poll to its request); every other
  route needs `Authorization: Bearer <host token>` (`HostStore.check/1`) and answers 401
  `{"error": "auth"}` without one.
  """
  use Phoenix.Controller, formats: []
  import Plug.Conn
  alias PoliankaWeb.ExtHttp.{HostStore, Ops}
  alias HostStore.PairError

  # ---------------------------------------------------------------- pairing (public)

  def pair_start(conn, p) do
    r = HostStore.start(to_string(p["host_alias"] || ""), str(p["hostname"]), client_ip(conn), header(conn, "user-agent"))
    urls = approve_urls(conn, r["code"])
    json(conn, Map.merge(r, %{"approve_url" => hd(urls), "approve_urls" => urls, "cli" => "polianka-hub host approve #{r["code"]}"}))
  rescue
    e in PairError -> pair_err(conn, e)
  end

  def pair_poll(conn, p) do
    json(conn, HostStore.poll(to_string(p["pair_id"] || ""), to_string(p["poll_secret"] || "")))
  rescue
    e in PairError -> pair_err(conn, e)
  end

  defp pair_err(conn, e), do: conn |> put_status(e.status) |> json(%{"error" => e.code, "detail" => e.detail})

  defp approve_urls(conn, code) do
    base = "#{conn.scheme}://#{conn.host}#{port(conn)}"
    first = "#{base}/pair?code=#{code}"
    ph = System.get_env("POLIANKA_PUBLIC_HOST")

    if ph not in [nil, "", "127.0.0.1", "localhost"] and not String.contains?(first, ph),
      do: [first, "https://#{ph}/pair?code=#{code}"],
      else: [first]
  end

  defp port(%{scheme: :http, port: 80}), do: ""
  defp port(%{scheme: :https, port: 443}), do: ""
  defp port(conn), do: ":#{conn.port}"

  defp client_ip(conn) do
    case header(conn, "x-forwarded-for") do
      x when is_binary(x) and x != "" -> x |> String.split(",") |> hd() |> String.trim()
      _ -> conn.remote_ip |> :inet.ntoa() |> to_string()
    end
  end

  # ---------------------------------------------------------------- host token routes

  def topics(conn, _p) do
    with {:ok, alias} <- auth(conn), do: json(conn, %{"host" => alias, "topics" => Ops.topic_list()})
  end

  def projects(conn, _p) do
    with {:ok, alias} <- auth(conn) do
      projects =
        for t <- Ops.topic_list() do
          %{"id" => t["name"], "title" => t["name"], "updated_at" => t["updated_at"], "archived" => t["archived"],
            "topics" => [Map.put(t, "project_archived", false)]}
        end

      json(conn, %{"host" => alias, "projects" => projects})
    end
  end

  def host_revoke(conn, _p) do
    with {:ok, alias} <- auth(conn) do
      HostStore.revoke_host(alias)
      Ops.close_host(alias)
      json(conn, %{"revoked" => alias})
    end
  end

  def topic_archive(conn, %{"tid" => tid} = p) do
    with {:ok, _} <- auth(conn), do: reply(conn, Ops.archive_topic(tid, stop_arg(p["stop_sessions"]), "human", "tui"))
  end

  def topic_unarchive(conn, %{"tid" => tid}) do
    with {:ok, _} <- auth(conn), do: reply(conn, Ops.unarchive_topic(tid, "human", "tui"))
  end

  def topic_rename(conn, %{"tid" => tid} = p) do
    with {:ok, _} <- auth(conn), do: reply(conn, Ops.rename_topic(tid, to_string(p["name"] || ""), "human", "tui"))
  end

  def session_archive(conn, %{"sid" => sid} = p) do
    with {:ok, _} <- auth(conn), do: reply(conn, Ops.archive_session(sid, actor(p), via(p)))
  end

  def session_unarchive(conn, %{"sid" => sid} = p) do
    with {:ok, _} <- auth(conn), do: reply(conn, Ops.unarchive_session(sid, actor(p), via(p)))
  end

  def blob(conn, p) do
    with {:ok, _} <- auth(conn), do: PoliankaWeb.BlobController.show(conn, p)
  end

  @run_re ~r/\A[A-Za-z0-9_.-]{1,120}\z/
  @topic_re ~r/\A[a-z0-9-]{1,40}\z/
  def evals(conn, %{"run_id" => run_id}) do
    with {:ok, _} <- auth(conn) do
      b = conn.body_params
      raw_len = conn |> get_req_header("content-length") |> List.first() |> to_int()
      topic = if is_map(b), do: b["topic"] || b["project"]
      md = (is_map(b) && b["report_md"]) || ""

      cond do
        raw_len > 4 * 1024 * 1024 ->
          err(conn, 413, %{"error" => "too_large"})

        not is_map(b) or match?(%Plug.Conn.Unfetched{}, b) or b == %{} and raw_len == 0 ->
          err(conn, 400, %{"error" => "invalid_args", "detail" => "json"})

        not Regex.match?(@run_re, run_id) or run_id in [".", ".."] or not is_binary(topic) or not Regex.match?(@topic_re, topic) ->
          err(conn, 400, %{"error" => "invalid_args", "detail" => "run_id/topic"})

        not is_binary(md) or byte_size(md) > 256 * 1024 ->
          err(conn, 400, %{"error" => "invalid_args", "detail" => "report_md must be a string ≤ 256 KB"})

        true ->
          d = Path.join([Application.get_env(:polianka, :data_dir, Path.expand("var/data")), "evals", topic, run_id])
          File.mkdir_p!(d)
          File.write!(Path.join(d, "report.md"), md)
          File.write!(Path.join(d, "metrics.json"), JSON.encode!(b["metrics"] || %{}))
          meta = Map.merge(if(is_map(b["meta"]), do: b["meta"], else: %{}), %{"feature" => b["feature"], "uploaded_at" => DateTime.utc_now() |> DateTime.to_iso8601()})
          File.write!(Path.join(d, "meta.json"), JSON.encode!(meta))
          json(conn, %{"ok" => true, "path" => "evals/#{topic}/#{run_id}"})
      end
    end
  end

  # ---------------------------------------------------------------- helpers

  defp auth(conn) do
    tok =
      case header(conn, "authorization") do
        <<b::binary-size(7), t::binary>> -> if String.downcase(b) == "bearer ", do: String.trim(t)
        _ -> nil
      end

    case HostStore.check(tok) do
      {:ok, a} -> {:ok, a}
      :error -> err(conn, 401, %{"error" => "auth"})
    end
  end

  defp reply(conn, {:ok, body}), do: json(conn, body)
  defp reply(conn, {:error, status, body}), do: err(conn, status, body)

  defp err(conn, status, body), do: conn |> put_status(status) |> json(body)

  defp header(conn, h), do: conn |> get_req_header(h) |> List.first()
  defp str(nil), do: nil
  defp str(s), do: to_string(s)

  defp to_int(nil), do: 0
  defp to_int(s), do: (case Integer.parse(s) do {n, _} -> n; _ -> 0 end)

  defp stop_arg(v) when v in [nil, ""], do: nil
  defp stop_arg(v) when is_boolean(v), do: v
  defp stop_arg(v), do: String.downcase(to_string(v)) in ~w(1 true stop yes on)

  defp actor(p), do: if(p["actor"] in ~w(human agent), do: p["actor"], else: "human")
  defp via(p), do: if(p["via"] in ~w(tui web cli socket agent), do: p["via"], else: "tui")
end
