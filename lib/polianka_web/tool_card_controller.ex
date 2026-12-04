defmodule PoliankaWeb.ToolCardController do
  @moduledoc """
  `GET /frag/toolcard/:nid/*eid`: the card behind a hub tool call in a transcript, shown in the
  popup that `start_card.js` opens for `[data-pop]` (the tool row's name and args carry it).

    * `hub_spawn` → the session's Start card (`PoliankaWeb.Components.StartCard`) when one exists,
      else a card built from the spawn args (task, mode, model, thinking, access, done when),
      with a link to the session.
    * `hub_send` / `contact_parent` → the target session with the message.
    * `hub_action` → the action, its args and the run outcome.
  """
  use Phoenix.Controller, formats: [:html]
  import Plug.Conn
  alias Phoenix.HTML.Safe
  alias PoliankaWeb.Components.StartCard
  alias PoliankaWeb.Read
  alias PoliankaWeb.SessionLive.Md

  @tools ~w(hub_spawn hub_send contact_parent hub_action)
  def tools, do: @tools

  def show(conn, %{"nid" => nid, "eid" => eid}) do
    eid = Enum.join(List.wrap(eid), "/")

    with {:ok, e, res} <- Read.tool_call(nid, eid),
         tool = get_in(e, ["body", "tool"]) || %{},
         name when name in @tools <- tool["name"] do
      args = args_of(tool["args"])
      out = to_string((res && get_in(res, ["body", "text"])) || "")
      html = card(name, nid, args, out, res)

      conn |> put_resp_content_type("text/html") |> put_resp_header("cache-control", "no-store") |> send_resp(200, html)
    else
      {:error, :not_found} -> send_resp(conn, 404, "no such tool call")
      {:error, e} -> send_resp(conn, 503, "could not load: #{inspect(e)}")
      _ -> send_resp(conn, 422, "no card for this tool")
    end
  end

  defp args_of(%{} = a), do: a

  defp args_of(s) when is_binary(s),
    do:
      (case JSON.decode(s) do
         {:ok, %{} = a} -> a
         _ -> %{}
       end)

  defp args_of(_), do: %{}

  @doc false
  def card("hub_spawn", nid, a, out, res), do: spawn_card(nid, a, out, res)

  def card(name, nid, a, out, res) when name in ["hub_send", "contact_parent"], do: send_card(name, nid, a, out, res)

  def card("hub_action", nid, a, out, res), do: action_card(nid, a, out, res)

  defp spawn_card(nid, a, out, res) do
    tid = topic(nid)
    sess = spawned(tid, a, out)
    ask = sess && start_ask(tid, sess["id"])

    start =
      with %{"id" => aid} <- ask, {:ok, v} <- StartCard.load(aid, topic: tid) do
        Phoenix.HTML.Safe.to_iodata(StartCard.popup(%{v: v, __changed__: nil})) |> IO.iodata_to_binary()
      else
        _ -> nil
      end

    head = session_bar(sess, a["name"], "spawned")

    if start do
      ~s(<div class="tc-card" data-tool-card="hub_spawn">) <> String.replace(head, x(), "") <> start <> "</div>"
    else
      spawn_fallback(head, a, out, res)
    end
  end

  defp send_card(name, nid, a, out, res) do
    tid = topic(nid)
    to = if name == "contact_parent", do: parent_of(tid, nid), else: target(tid, nid, a["to"])

    label =
      if name == "contact_parent",
        do: "to parent" <> if(a["reason"], do: " · #{text(a["reason"])}", else: ""),
        else: "message"

    msg = a["message"] || a["text"] || ""

    wrap(
      name,
      session_bar(to, a["to"], label) <>
        kv(Enum.reject([{"as", a["as"]}, {"reason", a["reason"]}], fn {_, v} -> v in [nil, ""] end)) <>
        ~s(<div class="sc-task"><div class="md">#{md(msg)}</div></div>) <> result(out, res)
    )
  end

  defp action_card(nid, a, out, res) do
    tid = topic(nid)

    run =
      case Regex.run(~r/\bact_[A-Za-z0-9]+/, out) do
        [r] -> r
        _ -> nil
      end

    rows =
      Enum.reject(
        [
          {"action", a["name"] || a["action"]},
          {"run", run},
          {"args", fmt(Polianka.ContextRef.strip_deep(Map.drop(a, ["name", "action", "intent"])))}
        ],
        fn {_, v} -> v in [nil, "", "{}"] end
      )

    link = action_link(tid, a)

    wrap(
      "hub_action",
      ~s(<div class="acc-head"><span class="acc-icon">⚙</span>#{link}#{x()}</div>) <> kv(rows) <> result(out, res)
    )
  end

  defp spawn_fallback(head, a, out, res) do
    rows =
      [
        {"mode", a["mode"]},
        {"role", a["role"]},
        {"model", a["model"]},
        {"thinking", a["thinking"]},
        {"access", fmt(a["access"])},
        {"cwd", a["cwd"]}
      ]
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)

    done = List.wrap(a["done_when"]) |> Enum.map(&text/1)

    wrap(
      "hub_spawn",
      head <>
        ~s(<div class="sc-task" data-sc-task><div class="md">#{md(a["task"] || a["prompt"] || "")}</div></div>) <>
        if(done != [],
          do:
            ~s(<div class="pa-h">Done when</div><ul class="pa-check">) <>
              Enum.map_join(done, "", &~s(<li><span class="pa-box">☐</span><span>#{esc(&1)}</span></li>)) <> "</ul>",
          else: ""
        ) <>
        kv(rows) <> result(out, res)
    )
  end

  defp action_link(tid, a) do
    if tid,
      do: ~s(<a class="acc-name" href="/t/#{esc(tid)}">#{esc(a["name"] || a["action"] || "action")}</a>),
      else: esc(a["name"] || "action")
  end

  # ---------------------------------------------------------------- lookups

  defp topic(nid),
    do:
      (case Read.topic_of(nid) do
         {:ok, t} -> t
         _ -> nil
       end)

  defp sessions(nil), do: []

  defp sessions(tid),
    do:
      (case Read.table(tid, "sessions") do
         {:ok, l} when is_list(l) -> l
         _ -> []
       end)

  @doc false
  def spawned(tid, a, out) do
    ss = sessions(tid)
    ids = Regex.scan(~r/\bs_[0-9A-Za-z]{26}\b/, out) |> List.flatten()

    Enum.find_value(ids, fn id -> Enum.find(ss, &(String.downcase(to_string(&1["id"])) == String.downcase(id))) end) ||
      (is_binary(a["name"]) && ss |> Enum.filter(&(&1["name"] == a["name"])) |> List.last())
  end

  defp target(tid, nid, to) when is_binary(to) do
    ss = sessions(tid)

    cond do
      to == "manager" -> Enum.find(ss, &(&1["is_root"] in [1, true])) || Enum.find(ss, &(&1["name"] == "manager"))
      to == "parent" -> parent_of(tid, nid)
      true -> Enum.find(ss, &(&1["id"] == to)) || ss |> Enum.filter(&(&1["name"] == to)) |> List.last()
    end
  end

  defp target(_, _, _), do: nil

  defp parent_of(tid, nid) do
    ss = sessions(tid)
    me = Enum.find(ss, &(&1["id"] == nid)) || %{}
    Enum.find(ss, &(&1["id"] == me["parent"]))
  end

  defp start_ask(nil, _), do: nil

  defp start_ask(tid, sid) do
    case Read.table(tid, "asks") do
      {:ok, l} when is_list(l) ->
        l |> Enum.filter(&start_ask?(&1, sid)) |> List.last()

      _ ->
        nil
    end
  end

  @doc false
  def start_ask?(r, sid) do
    ac = dec(r["access"])

    to_string(r["irreversible_class"]) == "access" and is_map(ac) and ac["op"] == "start" and
      (ac["session"] == sid or r["session"] == sid or proposal_session(ac["proposal"]) == sid)
  end

  # a proposal is a map with its session, or only its id (a string)
  defp proposal_session(%{"session" => s}), do: s
  defp proposal_session(_), do: nil

  defp dec(%{} = m), do: m

  defp dec(s) when is_binary(s),
    do:
      (case JSON.decode(s) do
         {:ok, m} -> m
         _ -> nil
       end)

  defp dec(_), do: nil

  # ---------------------------------------------------------------- html

  defp wrap(name, inner), do: ~s(<div class="sc-pop tc-card pcard" data-tool-card="#{name}">#{inner}</div>)

  defp x,
    do: "<button type=\"button\" class=\"sc-x\" data-sc-close aria-label=\"Close\" title=\"Close (Esc)\">✕</button>"

  defp session_bar(nil, name, label),
    do:
      ~s(<div class="acc-head"><span class="acc-icon">◈</span><span class="acc-name">#{esc(name || "session")}</span><span class="chip">#{esc(label)}</span><span class="small muted">no session row yet</span>#{x()}</div>)

  defp session_bar(s, _name, label) do
    meta = [s["status"], s["model"], s["mode"]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")

    ~s(<div class="acc-head"><span class="acc-icon">◈</span><a class="acc-name" href="/n/#{esc(s["id"])}" data-tc-session>#{esc(s["name"] || s["id"])}</a><span class="chip">#{esc(label)}</span><span class="small muted">#{esc(meta)}</span>#{x()}</div>)
  end

  defp kv([]), do: ""

  defp kv(rows),
    do:
      ~s(<ul class="pdf-fields">) <>
        Enum.map_join(rows, "", fn {k, v} -> ~s(<li><span class="pa-k">#{esc(k)}</span> #{esc(v)}</li>) end) <> "</ul>"

  defp result("", nil), do: ~s(<div class="small muted">no result yet</div>)

  defp result(out, res) do
    err = res && get_in(res, ["body", "tool", "is_error"])

    ~s(<details class="tc-res#{if err, do: " err", else: ""}"><summary>Result#{if err, do: " (error)", else: ""}</summary><pre class="tres">#{esc(out)}</pre></details>)
  end

  defp fmt(nil), do: nil
  defp fmt(v) when is_binary(v), do: v
  defp fmt(v), do: JSON.encode!(v)

  # agent-supplied args are any JSON: a map or list where text is expected must render, not crash the card
  defp text(v) when is_binary(v), do: v
  defp text(nil), do: ""
  defp text(v) when is_atom(v) or is_number(v), do: to_string(v)
  defp text(v), do: inspect(v, limit: 50)

  defp md(t),
    do: t |> text() |> Md.html() |> Safe.to_iodata() |> IO.iodata_to_binary()

  defp esc(v), do: v |> text() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
