defmodule Polianka.CLI do
  @moduledoc """
  `polianka` (spec §10, replaces `polianka-jcode`). `bin/polianka` is a thin shell wrapper:
  it sends argv to the running edge node (`<release> rpc "Polianka.CLI.rpc(<base64 argv>)"`),
  and acts on the reply, so the TUI process is a plain jcode client and quitting it ends nothing.

      polianka topic open [slug]     the folder's topic (created natively if new): exec the jcode TUI on its manager
      polianka topic [name]          start or resume the topic's manager session, exec jcode on it
      polianka attach <session>      attach jcode to any local session
      polianka attach <session> --host H   remote: ssh socket forward, then jcode
      polianka topic new <name> [--host EDGE]   create a native topic; its manager runs on EDGE
      polianka topics                list topics on this edge
      polianka socket <session>      print the daemon socket path (used by remote attach)

  Reply protocol (stdout of rpc): first line `exec`, `print` or `error`; for `exec` each
  following line is one argv element; otherwise the rest is text.

  The session side is a module (`config :polianka, :test_cli_sessions`, default
  `Polianka.Sessions`) with `ensure_manager(topic | nil) :: {:ok, %{socket: path}}`,
  `socket_for(session) :: {:ok, path}` and `list_topics() :: [%{id, title, state}]`.
  """
  alias Polianka.CLI.Open
  alias Polianka.CLI.TopicOps

  @doc "Entry from `bin/polianka`; prints the reply."
  def rpc(b64) do
    {argv, cwd} =
      case b64 |> Base.decode64!() |> JSON.decode!() do
        %{"argv" => a} = m -> {a, m["cwd"]}
        a when is_list(a) -> {a, nil}
      end

    env =
      case b64 |> Base.decode64!() |> JSON.decode!() do
        %{"env" => %{} = e} -> e
        _ -> %{}
      end

    IO.write(format(run(argv, nil, cwd, env)))
  end

  def format({:exec, argv}), do: Enum.join(["exec" | argv], "\n") <> "\n"
  def format({:print, text}), do: "print\n" <> text <> "\n"
  def format({:error, msg}), do: "error\n" <> msg <> "\n"
  # 75 (EX_TEMPFAIL): busy or still loading, the caller may ask again (topic_open.qnt)
  def format({:retry, msg}), do: "error 75\n" <> msg <> "\n"
  def format({:error, msg, code}), do: "error #{code}\n" <> msg <> "\n"

  def run(argv, api \\ nil, cwd \\ nil, env \\ %{})

  def run(["hub" | rest], _api, cwd, _env), do: Polianka.CLI.Hub.run(rest, cwd)

  # pjcode's picker: the topics of the caller's folder
  def run(["topic", "list"], _api, cwd, _env), do: Open.list_text(cwd, Polianka.Config.get(:cli_open))

  # TS-free pjcode: open (or create) the topic of the caller's folder
  def run(["topic", "open" | rest], _api, cwd, env) do
    case Enum.reject(rest, &(&1 == "--headless")) do
      [] -> Open.run(nil, cwd, env, Polianka.Config.get(:cli_open))
      [slug] -> Open.run(slug, cwd, env, Polianka.Config.get(:cli_open))
      _ -> {:error, usage()}
    end
  end

  # close the folder's topic on purpose: its sessions stop when their turns end, reopening resumes them
  def run(["topic", "close" | rest], _api, cwd, _env), do: one_slug(rest, &Open.close(&1, cwd, open_cfg()))

  # pjcode's host node probe (step 7b): "live" when this node runs the folder's topic, else "none"; read-only
  def run(["topic", "owner" | rest], _api, cwd, _env), do: one_slug(rest, &Open.owner(&1, cwd, open_cfg()))

  # the topic's jcode renews its root lease (the TUI heartbeat from bin/polianka-leave): `topic attach [slug] [pid]`
  def run(["topic", "attach" | rest], _api, cwd, _env) do
    case rest do
      [] -> Open.attach(nil, cwd, nil, Polianka.Config.get(:cli_open))
      [slug] -> Open.attach(slug, cwd, nil, Polianka.Config.get(:cli_open))
      [slug, pid] -> Open.attach(slug, cwd, pid, Polianka.Config.get(:cli_open))
      _ -> {:error, usage()}
    end
  end

  # rename, merge, move a topic's folder, archive: explicit topic ids, dry run first (CLI.TopicOps)
  def run(["topic" | rest] = argv, api, cwd, env) do
    if TopicOps.handles?(rest),
      do: TopicOps.run(rest, cwd),
      else: dispatch(argv, api || Polianka.Config.get(:test_cli_sessions), cwd, env)
  end

  def run(argv, api, cwd, env), do: dispatch(argv, api || Polianka.Config.get(:test_cli_sessions), cwd, env)

  defp one_slug([], f), do: f.(nil)
  defp one_slug([slug], f), do: f.(slug)
  defp one_slug(_, _f), do: {:error, usage()}

  defp open_cfg, do: Polianka.Config.get(:cli_open)

  defp dispatch(argv, api, cwd, env) do
    legacy? = Code.ensure_loaded?(api) and function_exported?(api, :ensure_manager, 1)

    case argv do
      ["topic", "new" | rest] ->
        new_topic(api, rest)

      ["topic" | name] when not legacy? and length(name) <= 1 ->
        run(["topic", "open" | name], api, cwd, env)

      ["topic"] ->
        manager(api, nil)

      ["topic", name] ->
        manager(api, name)

      ["attach", sid] ->
        with {:ok, path} <- safe(fn -> api.socket_for(sid) end), do: {:exec, with_name(sid, jcode(path))}

      ["socket", sid] ->
        with {:ok, path} <- safe(fn -> api.socket_for(sid) end), do: {:print, path}

      ["topics"] ->
        with {:ok, l} <- safe(fn -> {:ok, api.list_topics()} end), do: {:print, table(l)}

      _ ->
        {:error, usage()}
    end
  end

  defp manager(api, name) do
    with {:ok, %{socket: path}} <- safe(fn -> api.ensure_manager(name) end), do: {:exec, jcode(path)}
  end

  defp new_topic(api, args) do
    {host, words} = take_host(args, nil, [])

    case Enum.join(words, " ") |> String.trim() do
      "" ->
        {:error, usage()}

      name ->
        host = host || default_edge()

        create =
          if Code.ensure_loaded?(api) and function_exported?(api, :create_topic, 2),
            do: fn -> api.create_topic(name, host: host) end,
            else: fn -> Polianka.Topic.create(name, host: host) end

        with {:ok, %{topic: t, manager: m}} <- safe(create),
             do: {:print, "created topic #{t} on #{host} (manager #{m}); `polianka topic #{t}` to attach"}
    end
  end

  defp take_host(["--host", h | rest], _, acc), do: take_host(rest, h, acc)
  defp take_host([w | rest], h, acc), do: take_host(rest, h, [w | acc])
  defp take_host([], h, acc), do: {h, Enum.reverse(acc)}

  @doc false
  def default_edge do
    (Polianka.Config.get(:edge_link) || [])[:edge] || Polianka.Jcode.Daemon.edge_id()
  end

  defp safe(f) do
    case f.() do
      {:ok, _} = ok -> ok
      {:error, e} -> {:error, "polianka: #{fmt(e)}"}
      other -> {:error, "polianka: unexpected #{inspect(other)}"}
    end
  rescue
    UndefinedFunctionError -> {:error, "polianka: the edge has no session service yet"}
    e -> {:error, "polianka: " <> Exception.message(e)}
  catch
    :exit, r -> {:error, "polianka: edge busy or down (#{inspect(r)})"}
  end

  defp fmt(e) when is_binary(e), do: e
  defp fmt(e), do: inspect(e)

  # a child session's TUI shows its topic's name in the footer too
  defp with_name(sid, argv) do
    case Open.name_env(sid) do
      [] -> argv
      env -> ["env" | env] ++ argv
    end
  end

  def jcode(path), do: [System.get_env("PE_JCODE_BIN") || "jcode", "--socket", path]

  defp table([]), do: "(no topics)"

  defp table(l),
    do:
      Enum.map_join(l, "\n", fn t -> "#{t[:id] || t["id"]}\t#{t[:state] || t["state"]}\t#{t[:title] || t["title"]}" end)

  def usage,
    do:
      "usage: polianka topic open [slug] | topic close [slug] | topic owner [slug] | topic preview|merge|move|undo|rename|archive (see CLI.TopicOps) | topic [name] | topic new <name> [--host EDGE] | attach <session> [--host H] | topics | socket <session>"
end
