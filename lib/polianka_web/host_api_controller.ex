defmodule PoliankaWeb.HostApiController do
  @moduledoc """
  Host-token HTTP API: pairing (`/api/pair/start|poll`), blob fetch and eval upload.

  Auth: `/api/pair/start|poll` are public (the poll secret binds a poll to its request); every other
  route needs `Authorization: Bearer <host token>` (`HostStore.check/1`) and answers 401
  `{"error": "auth"}` without one.
  """
  alias Polianka.Persist.Raw

  use Phoenix.Controller, formats: []
  import Plug.Conn
  alias Polianka.TopicLink.Owner
  alias PoliankaWeb.ExtHttp.HostStore
  alias PoliankaWeb.ExtHttp.HostStore.PairError

  # ---------------------------------------------------------------- pairing (public)

  def pair_start(conn, p) do
    r =
      HostStore.start(to_string(p["host_alias"] || ""), str(p["hostname"]), client_ip(conn), header(conn, "user-agent"),
        replace: p["replace"] in [true, "true", "1"]
      )

    urls = approve_urls(conn, r["code"])
    json(conn, Map.merge(r, %{"approve_url" => hd(urls), "approve_urls" => urls, "cli" => "open #{hd(urls)}"}))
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
    first = "#{base}/pair/#{code}"
    ph = System.get_env("POLIANKA_PUBLIC_HOST")

    if ph not in [nil, "", "127.0.0.1", "localhost"] and not String.contains?(first, ph),
      do: [first, "https://#{ph}/pair/#{code}"],
      else: [first]
  end

  defp port(%{scheme: :http, port: 80}), do: ""
  defp port(%{scheme: :https, port: 443}), do: ""
  defp port(conn), do: ":#{conn.port}"

  defp client_ip(conn), do: PoliankaWeb.ClientIp.get(conn)

  def blob(conn, p) do
    with {:ok, _} <- auth(conn), do: PoliankaWeb.BlobController.show(conn, p)
  end

  @run_re ~r/\A[A-Za-z0-9_.-]{1,120}\z/
  @topic_re ~r/\A[a-z0-9-]{1,40}\z/
  def evals(conn, %{"run_id" => run_id}) do
    with {:ok, _} <- auth(conn) do
      case eval_check(conn, run_id) do
        {:error, status, body} -> err(conn, status, body)
        {:ok, topic, b} -> json(conn, write_eval(topic, run_id, b))
      end
    end
  end

  defp eval_check(conn, run_id) do
    b = conn.body_params
    raw_len = conn |> get_req_header("content-length") |> List.first() |> to_int()
    topic = if is_map(b), do: b["topic"] || b["project"]
    md = (is_map(b) && b["report_md"]) || ""

    cond do
      raw_len > 4 * 1024 * 1024 -> {:error, 413, %{"error" => "too_large"}}
      not json_body?(b, raw_len) -> {:error, 400, invalid("json")}
      not valid_ids?(run_id, topic) -> {:error, 400, invalid("run_id/topic")}
      not is_binary(md) or byte_size(md) > 256 * 1024 -> {:error, 400, invalid("report_md must be a string ≤ 256 KB")}
      true -> {:ok, topic, b}
    end
  end

  defp json_body?(b, raw_len),
    do: is_map(b) and not match?(%Plug.Conn.Unfetched{}, b) and not (b == %{} and raw_len == 0)

  defp invalid(detail), do: %{"error" => "invalid_args", "detail" => detail}

  defp valid_ids?(run_id, topic) do
    Regex.match?(@run_re, run_id) and run_id not in [".", ".."] and is_binary(topic) and Regex.match?(@topic_re, topic)
  end

  defp write_eval(topic, run_id, b) do
    d = Path.join([Polianka.Config.get(:data_dir), "evals", topic, run_id])
    File.mkdir_p!(d)
    Raw.write!(:export, Path.join(d, "report.md"), b["report_md"] || "")
    Raw.write!(:export, Path.join(d, "metrics.json"), JSON.encode!(b["metrics"] || %{}))
    extra = %{"feature" => b["feature"], "uploaded_at" => DateTime.to_iso8601(DateTime.utc_now())}

    Raw.write!(
      :export,
      Path.join(d, "meta.json"),
      JSON.encode!(Map.merge(if(is_map(b["meta"]), do: b["meta"], else: %{}), extra))
    )

    %{"ok" => true, "path" => "evals/#{topic}/#{run_id}"}
  end

  # ---------------------------------------------------------------- topic owner (host token)

  @owner_slug ~r/\A[a-z0-9][a-z0-9-]{0,39}\z/

  @doc """
  `GET /api/topic_owner?slug=&cwd=`: which node holds the topic named `slug` (bin/polianka on a machine with no hub
  of its own asks this before it creates a topic). The slug in that folder first, else the slug anywhere (a name
  stays unique across machines): `{"owner": "topic_node", "topic", "home", "slug"}`, 409 `several`, or
  `{"owner": "none"}`.
  """
  def topic_owner(conn, p) do
    with {:ok, _} <- auth(conn) do
      slug = p["slug"]
      cwd = p["cwd"]

      if is_binary(slug) and Regex.match?(@owner_slug, slug) and is_binary(cwd) and Path.type(cwd) == :absolute,
        do: owner_reply(conn, owner_of(slug, cwd), slug),
        else: err(conn, 400, invalid("slug/cwd"))
    end
  end

  defp owner_of(slug, cwd) do
    case Owner.moved(slug, cwd) do
      :none -> Owner.moved(slug, nil)
      found -> found
    end
  end

  defp owner_reply(conn, {:ok, r}, slug),
    do: json(conn, %{"owner" => "topic_node", "topic" => r["topic"], "home" => r["home"], "slug" => r["slug"] || slug})

  defp owner_reply(conn, {:several, rows}, _slug),
    do: err(conn, 409, %{"error" => "several", "topics" => Enum.map(rows, & &1["topic"])})

  defp owner_reply(conn, _none, _slug), do: json(conn, %{"owner" => "none"})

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

  defp err(conn, status, body), do: conn |> put_status(status) |> json(body)

  defp header(conn, h), do: conn |> get_req_header(h) |> List.first()
  defp str(nil), do: nil
  defp str(s), do: to_string(s)

  defp to_int(nil), do: 0

  defp to_int(s),
    do:
      (case Integer.parse(s) do
         {n, _} -> n
         _ -> 0
       end)
end
