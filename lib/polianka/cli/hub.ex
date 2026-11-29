defmodule Polianka.CLI.Hub do
  @moduledoc """
  The pi-hub verbs of `polianka` (TS ext/cli/pi-hub.ts, 02 §8.2), run on the edge node:

      status [--json] · ls · asks [--all] [--json] · answer <ask|n> [option] [--text T]
      withdraw <ask|n> · send <session> <text…> [--steer|--follow-up] · abort <session>
      pause|kill <session> · resume <session> [--idle] · hold|ask|assume [session]
      here | away [until <iso>] · inbox [--all]

  Topic: `--topic`, else the live root whose folder contains the caller's cwd, else the only
  live root (`pick_root/3`). Exit codes as in TS: 0 ok, 2 ambiguous/usage, 3 no live root,
  4 rejected, 5 already answered.

  The edge side is a module (`config :polianka, :test_cli_hub`, default this module) with
  `roots() :: [%{topic, topic_name, folder}]`, `sessions() :: [map]`, `rows(topic, table) :: {:ok, [map]}`,
  `cmd(map) :: map` (Edge.Runtime.handle) and `query(topic, op, args) :: {:ok, data} | {:error, e}`.
  """

  alias Polianka.Edge.Runtime

  @verbs ~w(status ls asks answer withdraw send abort pause kill resume hold ask assume here away inbox)
  @live ~w(starting working idle waiting blocked paused running)
  @value_flags ~w(text topic until)

  def verbs, do: @verbs

  # ------------------------------------------------------------ default edge backend

  def roots do
    for s <- sessions(), s["role"] in ["manager", "root"], s["status"] not in ["complete", "killed", "dead"] do
      %{"topic" => s["topic"], "topic_name" => s["topic_name"] || s["topic"], "folder" => s["folder"] || s["cwd"] || ""}
    end
    |> Enum.uniq_by(& &1["topic"])
  end

  def sessions, do: Runtime.sessions() |> Map.values()
  def rows(topic, table), do: Polianka.Topic.rows(topic, table)
  def cmd(c), do: Runtime.handle(c)
  def query(topic, op, args), do: Polianka.Topic.call(topic, {:query, op, args}, 10_000)

  # ------------------------------------------------------------ cli

  @doc "Runs one verb. Returns `{:print, text}` or `{:error, text, exit_code}`."
  def run(argv, cwd, api \\ nil) do
    api = api || (Polianka.Config.get(:test_cli_hub) || __MODULE__)
    {flags, pos} = parse(argv)
    verb = List.first(pos)

    cond do
      verb not in @verbs -> usage()
      verb == "ls" -> ls(api)
      true -> on_root(verb, pos, flags, cwd, api)
    end
  rescue
    e -> {:error, "pi-hub: " <> Exception.message(e), 4}
  catch
    :exit, r -> {:error, "pi-hub: edge busy or down (#{inspect(r, limit: 5)})", 3}
  end

  defp on_root(verb, pos, flags, cwd, api) do
    case pick_root(api.roots(), cwd || "", flags["topic"]) do
      {:ok, root} -> verb(verb, pos, flags, root["topic"], api)
      {:error, msg, code} -> {:error, "pi-hub: " <> msg, code}
    end
  end

  def parse(argv), do: parse(argv, %{}, [])
  defp parse(["--" <> k, v | rest], f, p) when k in @value_flags, do: parse(rest, Map.put(f, k, v), p)
  defp parse(["--" <> k | rest], f, p), do: parse(rest, Map.put(f, k, true), p)
  defp parse([a | rest], f, p), do: parse(rest, f, [a | p])
  defp parse([], f, p), do: {f, Enum.reverse(p)}

  @doc "Pick the live root: `topic`, else roots whose folder contains cwd, else the only root (TS pickRoot)."
  def pick_root(roots, cwd, topic \\ nil)

  def pick_root(roots, _cwd, topic) when is_binary(topic) do
    case Enum.filter(roots, &(&1["topic"] == topic or &1["topic_name"] == topic)) do
      [r] -> {:ok, r}
      [] -> {:error, "no live root for topic #{topic}", 3}
      _ -> {:error, "ambiguous topic #{topic}", 2}
    end
  end

  def pick_root(roots, cwd, _) do
    here =
      Enum.filter(
        roots,
        &(&1["folder"] not in [nil, ""] and (cwd == &1["folder"] or String.starts_with?(cwd, &1["folder"] <> "/")))
      )

    # nested topic folders: the deepest one is the topic of this directory
    deepest = Enum.max_by(here, &String.length(&1["folder"]), fn -> nil end)
    here = if deepest, do: Enum.filter(here, &(&1["folder"] == deepest["folder"])), else: here

    cond do
      length(here) == 1 ->
        {:ok, hd(here)}

      here != [] ->
        {:error, "several topics live here: #{Enum.map_join(here, ", ", & &1["topic_name"])} (use --topic)", 2}

      length(roots) == 1 ->
        {:ok, hd(roots)}

      roots == [] ->
        {:error, "no live polianka root on this host", 3}

      true ->
        {:error,
         "several live roots: #{Enum.map_join(roots, ", ", &"#{&1["topic_name"]} (#{&1["folder"]})")} (use --topic)", 2}
    end
  end

  defp ls(api) do
    case api.roots() do
      [] -> {:print, "no live roots"}
      rs -> {:print, Enum.map_join(rs, "\n", &"#{&1["topic_name"]}\t#{&1["topic"]}\t#{&1["folder"]}")}
    end
  end

  defp verb("status", _pos, flags, topic, api), do: status(flags, topic, api)
  defp verb("asks", _pos, flags, topic, api), do: asks(flags, topic, api)
  defp verb(v, pos, flags, topic, api) when v in ["answer", "withdraw"], do: answer(v, pos, flags, topic, api)
  defp verb(v, pos, flags, topic, api) when v in ["send", "abort"], do: send_abort(v, pos, flags, topic, api)
  defp verb(v, pos, flags, topic, api) when v in ["pause", "kill", "resume"], do: node_op(v, pos, flags, topic, api)
  defp verb(v, pos, _flags, topic, api) when v in ["hold", "ask", "assume"], do: autonomy(v, pos, topic, api)
  defp verb(v, pos, flags, topic, api) when v in ["here", "away"], do: presence(v, pos, flags, topic, api)
  defp verb("inbox", _pos, flags, topic, api), do: inbox(flags, topic, api)
  defp verb(_, _, _, _, _), do: usage()

  defp status(flags, topic, api) do
    ss = Enum.filter(api.sessions(), &(&1["topic"] == topic))
    asks = open_asks(api, topic, false)

    if flags["json"] do
      {:print, JSON.encode!(%{"topic" => topic, "sessions" => ss, "asks" => asks})}
    else
      lines =
        ["#{topic} · #{length(ss)} sessions · #{length(asks)} open asks"] ++
          Enum.map(ss, fn s ->
            root = s["role"] in ["manager", "root"]

            "  #{if root, do: "▸ ", else: "  └ "}#{s["name"] || s["id"]}#{if root, do: " (root)", else: ""}  #{s["status"]}  #{s["status_detail"] || ""}"
            |> String.trim_trailing()
          end) ++
          Enum.map(
            asks,
            &"  ❓ #{&1["id"]} [#{&1["node"]}] #{&1["takeaway"]}#{if blocking?(&1), do: " (blocking)", else: ""}"
          )

      {:print, Enum.join(lines, "\n")}
    end
  end

  defp asks(flags, topic, api) do
    asks = open_asks(api, topic, flags["all"] == true)

    cond do
      flags["json"] ->
        {:print, JSON.encode!(asks)}

      asks == [] ->
        {:print, "no open asks"}

      true ->
        {:print,
         asks
         |> Enum.with_index(1)
         |> Enum.map_join("\n", fn {a, i} ->
           head =
             "#{i}. #{a["id"]} · #{a["node"]} · #{if blocking?(a), do: "blocking", else: "non-blocking"}#{if a["status"] != "open", do: " · #{a["status"]}", else: ""}"

           opts =
             for o <- a["options"] || [],
                 do:
                   "     #{o["id"]}  #{o["label"]}#{if o["consequence"], do: " — #{o["consequence"]}", else: ""}#{if o["id"] == a["recommended"], do: "  ★", else: ""}"

           Enum.join([head, "   #{a["takeaway"]}" | opts], "\n")
         end)}
    end
  end

  defp answer(v, pos, flags, topic, api) do
    with {:ok, ref} <- arg(pos, 1),
         {:ok, ask} <- find_ask(api, topic, ref) do
      args = %{"ask" => ask["id"], "ask_record" => ask}

      args =
        if v == "withdraw",
          do: Map.put(args, "withdraw", true),
          else:
            args |> put_if("option", Enum.at(pos, 2)) |> put_if("text", if(is_binary(flags["text"]), do: flags["text"]))

      cond do
        v == "answer" and not (Map.has_key?(args, "option") or Map.has_key?(args, "text")) ->
          usage()

        v == "answer" and ask["status"] != "open" ->
          {:error, "pi-hub: ask #{ask["id"]} already #{ask["status"]}", 5}

        true ->
          c = %{"op" => "answer_ask", "session" => ask["session"] || ask["node"], "topic" => topic, "args" => args}
          reply(api.cmd(human(c)), if(v == "withdraw", do: "withdrawn #{ask["id"]}", else: "answered #{ask["id"]}"))
      end
    end
  end

  defp send_abort(v, pos, flags, topic, api) do
    with {:ok, name} <- arg(pos, 1),
         {:ok, sid} <- resolve(api, topic, name) do
      rpc =
        if v == "abort",
          do: %{"type" => "abort"},
          else: %{"type" => send_type(flags), "message" => Enum.join(Enum.drop(pos, 2), " ")}

      if v == "send" and rpc["message"] == "",
        do: usage(),
        else:
          reply(
            api.cmd(human(%{"op" => "rpc", "session" => sid, "topic" => topic, "rpc" => rpc})),
            if(v == "abort", do: "aborted", else: "sent")
          )
    end
  end

  defp node_op(v, pos, flags, topic, api) do
    with {:ok, name} <- arg(pos, 1),
         {:ok, sid} <- resolve(api, topic, name) do
      args = %{"node" => sid}

      args =
        if v == "resume",
          do: Map.merge(args, %{"reason" => "manual"}) |> put_if("idle", flags["idle"] == true || nil),
          else: args

      c = %{"op" => v, "session" => sid, "topic" => topic, "args" => args}
      reply(api.cmd(human(c)), "#{v}: #{name}")
    end
  end

  defp autonomy(v, pos, topic, api) do
    node =
      case Enum.at(pos, 1) do
        nil -> {:ok, nil}
        name -> resolve(api, topic, name)
      end

    with {:ok, sid} <- node do
      reply(
        api.cmd(
          human(%{"op" => "set_autonomy", "topic" => topic, "args" => %{"node" => sid, "level" => v, "topic" => topic}})
        ),
        "autonomy #{v}"
      )
    end
  end

  defp presence(v, pos, flags, topic, api) do
    until = flags["until"] || if(Enum.at(pos, 1) == "until", do: Enum.at(pos, 2))
    args = %{"state" => if(v == "here", do: "present", else: "away"), "until" => until, "topic" => topic}
    reply(api.cmd(human(%{"op" => "presence", "topic" => topic, "args" => args})), "presence: #{v}")
  end

  defp inbox(flags, topic, api) do
    case api.query(topic, "inbox", %{"scope" => if(flags["all"], do: "all", else: "topic")}) do
      {:ok, d} ->
        items = if is_list(d), do: d, else: d["items"] || []

        if items == [],
          do: {:print, "inbox empty"},
          else: {:print, Enum.map_join(items, "\n", &"#{&1["priority"]}\t#{&1["takeaway"]}\t#{&1["node"]}")}

      {:error, e} ->
        {:error, "pi-hub: #{inspect(e)}", 4}
    end
  end

  # ------------------------------------------------------------ helpers

  defp send_type(%{"steer" => true}), do: "steer"
  defp send_type(%{"follow-up" => true}), do: "follow_up"
  defp send_type(_), do: "prompt"

  defp human(c), do: Map.merge(c, %{"actor" => "lili", "via" => "cli"})

  defp reply(%{"accepted" => false} = r, _ok),
    do: {:error, "pi-hub: #{r["error"]}#{if r["detail"], do: ": #{r["detail"]}", else: ""}", 4}

  defp reply(%{"ok" => false} = r, _ok), do: {:error, "pi-hub: #{r["error"]}", 4}
  defp reply(_, ok), do: {:print, ok}

  defp arg(pos, i), do: if(s = Enum.at(pos, i), do: {:ok, s}, else: usage())

  defp put_if(m, _k, nil), do: m
  defp put_if(m, k, v), do: Map.put(m, k, v)

  defp blocking?(a), do: a["blocking"] in [1, true]

  defp open_asks(api, topic, all?) do
    {:ok, rows} = api.rows(topic, "asks")
    rows |> Enum.filter(&(all? or &1["status"] == "open")) |> Enum.sort_by(&(&1["created_at"] || ""))
  end

  defp find_ask(api, topic, ref) do
    {:ok, rows} = api.rows(topic, "asks")

    if ref =~ ~r/^\d+$/ do
      case Enum.at(open_asks(api, topic, false), String.to_integer(ref) - 1) do
        nil -> {:error, "pi-hub: no open ask ##{ref}", 4}
        a -> {:ok, a}
      end
    else
      case Enum.find(rows, &(&1["id"] == ref)) do
        nil -> {:error, "pi-hub: no ask #{ref}", 4}
        a -> {:ok, a}
      end
    end
  end

  defp resolve(api, topic, name) do
    # only a session of the chosen topic: an id or live name of another topic is "no session"
    ss = Enum.filter(api.sessions(), &(&1["topic"] == topic))

    case Enum.find(ss, &(&1["id"] == name)) || Enum.find(ss, &(&1["name"] == name and &1["status"] in @live)) ||
           Enum.find(ss, &(&1["name"] == name)) do
      nil -> {:error, "pi-hub: no session #{name}", 4}
      s -> {:ok, s["id"]}
    end
  end

  def usage do
    {:error,
     """
     usage: polianka [--topic <name|id>] <command>
       status [--json] · ls · asks [--all] [--json] · answer <ask|n> <option> [--text "…"]
       withdraw <ask|n> · send <session> <text…> [--steer|--follow-up] · abort <session>
       pause|kill <session> · resume <session> [--idle] · hold|ask|assume [session]
       here | away [until <iso>] · inbox [--all]\
     """, 2}
  end
end
