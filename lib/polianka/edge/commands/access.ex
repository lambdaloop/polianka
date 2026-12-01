defmodule Polianka.Edge.Commands.Access do
  @moduledoc "Pure part of the `grant` and `auto_add` family (step 10)."
  # credo:disable-for-this-file Credo.Check.Readability.MaxLineLength
  # credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
  # credo:disable-for-this-file Credo.Check.Refactor.ABCSize
  # credo:disable-for-this-file Credo.Check.Refactor.Nesting
  # credo:disable-for-this-file Credo.Check.Refactor.FunctionArity
  # credo:disable-for-this-file Credo.Check.Readability.WithSingleClause
  # credo:disable-for-this-file Credo.Check.Refactor.CondStatements
  # credo:disable-for-this-file Credo.Check.Refactor.MatchInCondition
  # credo:disable-for-this-file Credo.Check.Readability.PreferImplicitTry
  alias Polianka.Access.Envelope, as: AccessEnvelope
  alias Polianka.Edge.Commands.Access
  alias Polianka.Edge.Effects
  import Polianka.Edge.Runtime.Mirror
  import Polianka.Edge.Runtime.Util
  alias Polianka.Edge.Runtime.{Sessions, SettingsCache, SettingsChange}

  # web topic_settings keys (llm_ranking, auto_approve_starts, auto_relaunch, specs_to_manager); `from` makes it undoable
  # project_roots (option C): Lili's approved roots, validated here again and mirrored to the edge
  # projection Polianka.ProjectRoots.for_topic/1 reads (hub_worktree in a sibling repo)
  @topic_keys ~w(llm_ranking auto_approve_starts auto_relaunch project_roots specs_to_manager approval_mode)

  @doc "Plan of a grant command: `{:create, attrs}`, `{:revoke, id}` or `{:error, msg}`."
  @spec grant_plan(map, String.t() | nil) :: {:create, map} | {:revoke, String.t()} | {:error, String.t()}
  def grant_plan(c, sid) do
    a = c["args"] || c

    case a["op"] do
      "create" -> create_plan(c, a, sid)
      "revoke" -> revoke_plan(a)
      op -> {:error, "grant: unknown op #{inspect(op)}"}
    end
  end

  defp create_plan(c, a, sid) do
    cls = a["d12_class"] || a["class"]

    if is_binary(cls) and is_map(a["scope"] || %{}) do
      {:create,
       reject_nil(%{
         "class" => cls,
         "scope" => a["scope"] || %{},
         "topic" => c["topic"],
         "session" => a["session"] || sid,
         "by" => if(c["actor"] in [nil, "human"], do: "human", else: c["actor"]),
         "via" => a["via"] || "web",
         "when" => a["when"],
         # Carried as a note only: topic grants never expire, they stand until revoked (Lili's design, see
         # Broker.Grants.list/1). Nothing enforces this value.
         "expires_at" => a["expires_at"],
         "allows" => a["allows"] || a["note"],
         "note" => a["note"]
       })}
    else
      {:error, "grant: d12_class required"}
    end
  end

  defp revoke_plan(a) do
    gid = a["policy"] || a["grant"]
    if is_binary(gid), do: {:revoke, gid}, else: {:error, "grant: policy id required"}
  end

  @doc "Access after auto_add: the current write list plus `entry`, with a note on the path."
  @spec auto_add_next(map, String.t(), String.t()) :: map
  def auto_add_next(cur, entry, note) do
    next = Polianka.Tools.Hub.merge_access(cur, %{"write" => [entry]})
    Map.update(next, "write_notes", %{entry => note}, &Map.put(&1 || %{}, entry, note))
  end

  @doc "What auto_add tells the agent."
  @spec auto_add_text(String.t(), String.t(), boolean) :: String.t()
  def auto_add_text(entry, note, restart?) do
    "Added #{entry} to your writes (#{note})#{if restart?, do: "; it becomes writable when your session restarts, at a tool-call boundary or when your turn ends", else: ""}."
  end

  @doc "Every op this family owns."
  @spec ops() :: [String.t()]
  def ops, do: ["set_access", "set_settings", "auto_add", "grant", "write_files", "topic_settings"]

  @doc "Apply the command (its `op` is one of `ops/0`) to the runtime state: `{reply, state}`."
  @spec apply(map, map) :: {map, map}
  def apply(%{"op" => "write_files"} = c, st), do: do_write_files("write_files", c, st)
  def apply(%{"op" => "set_access"} = c, st), do: do_set_access("set_access", c, st)
  def apply(%{"op" => "set_settings"} = c, st), do: do_set_settings(c, st)
  def apply(%{"op" => "auto_add"} = c, st), do: do_auto_add("auto_add", c, st)
  def apply(%{"op" => "grant"} = c, st), do: do_grant("grant", c, st)
  def apply(%{"op" => "topic_settings"} = c, st), do: do_topic_settings("topic_settings", c, st)

  # ---- access (TS accessrt.ts cmdSet): persist, rebuild the sandbox, restart at the next turn boundary
  defp do_set_access("set_access", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    acc = a["access"] || c["access"]

    case row(st, sid) do
      nil ->
        {err("set_access: unknown session #{inspect(sid)}"), st}

      %{"role" => r} when r in ["manager", "root"] ->
        {err("set_access: the manager's access is fixed (read-only)"), st}

      _ when not is_map(acc) ->
        {err("set_access: access must be an Access object"), st}

      # TS accessrt.ts cmdSet: narrowing applies at once, widening needs confirm_widen
      s ->
        widens = PoliankaWeb.Actions.Access.widens(s["access"], acc)

        if widens != [] and (a["confirm_widen"] || c["confirm_widen"]) != true and c["internal"] != true,
          do:
            {Map.put(
               err("confirm_needed: this widens access (restarts the session at the end of its turn)"),
               "widens",
               widens
             ), st},
          else: Sessions.set_access(st, sid, s, acc, widens != [], c)
    end
  end

  # per-session settings (Access / Pace / Plan): see Polianka.Edge.Runtime.SettingsChange
  defp do_set_settings(c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)

    case row(st, sid) do
      nil ->
        {err("set_settings: unknown session #{inspect(sid)}"), st}

      %{"role" => r} when r in ["manager", "root"] ->
        {err("set_settings: the manager's settings are fixed"), st}

      s ->
        SettingsChange.change(st, sid, s, a["setting"], a["value"], c)
    end
  end

  # G24 (accessrt.ts autoAdd, D56): polianka adds a path it created for the session to its writes,
  # visibly (a note on the path, session.access_changed via auto_add); nil text when already covered
  defp do_auto_add("auto_add", c, st) do
    a = c["args"] || %{}
    sid = a["node"] || sid(c)
    entry = a["entry"]
    note = a["note"] || "added by polianka"

    case row(st, sid) do
      nil ->
        {err("auto_add: unknown session #{inspect(sid)}"), st}

      %{"role" => r} when r in ["manager", "root"] ->
        {ok(%{"text" => nil}), st}

      s ->
        cur = s["access"] || %{}
        next = Access.auto_add_next(cur, entry, note)

        if PoliankaWeb.Actions.Access.widens(cur, next) == [] do
          {ok(%{"text" => nil}), st}
        else
          {r, st} =
            Sessions.set_access(st, sid, s, next, true, Map.merge(c, %{"actor" => "polianka", "via" => "auto_add"}))

          restart = r["applies"] == "next_turn"
          {Map.put(r, "text", Access.auto_add_text(entry, note, restart)), st}
        end
    end
  end

  # standing grants (TS guard.grantCmd): create / revoke on this edge's broker grant projection
  defp do_grant("grant", c, st) do
    path = st.o[:grants_path] || Polianka.Broker.Grants.path()

    case Access.grant_plan(c, sid(c)) do
      {:error, msg} ->
        {err(msg), st}

      {:create, attrs} ->
        {ok(%{"grant" => Effects.create_grant(st, attrs, path)}), st}

      {:revoke, gid} ->
        Effects.revoke_grant(st, gid, sid(c), c["topic"], path)
        {ok(%{"grant" => gid, "revoked" => true}), st}
    end
  end

  # files a core tool wrote for this edge's checkout (hub_suggest: dev/suggestions/<id>.md);
  # relative paths only, kept under `root`
  defp do_write_files("write_files", c, st) do
    root = c["root"]
    files = c["files"] || []

    bad =
      Enum.find(files, fn f ->
        not is_binary(f["path"]) or Path.type(f["path"]) != :relative or ".." in Path.split(f["path"]) or
          not is_binary(f["text"])
      end)

    cond do
      not is_binary(root) or Path.type(root) != :absolute -> {err("write_files: root must be an absolute path"), st}
      bad != nil -> {err("write_files: bad file #{inspect(bad["path"])}"), st}
      true -> Effects.defer(c, st, {:write_files, root, files}, {__MODULE__, :files_written, [files]}, 20_000)
    end
  end

  # the files are written off the topic edge (Effects.defer): the reply comes when the last one is on disk
  @doc false
  def files_written(st, {:done, :ok}, files), do: {ok(%{"written" => Enum.map(files, & &1["path"])}), st}
  def files_written(st, {:done, {:error, e}}, _files), do: {err("write_files: #{inspect(e)}"), st}
  def files_written(st, failed, _files), do: {err("write_files: " <> inspect(failed, limit: 5)), st}

  defp do_topic_settings("topic_settings", c, st) do
    topic = c["topic"] || get_in(c, ["args", "topic"]) || (row(st, sid(c)) || %{})["topic"]
    patch = Map.take(get_in(c, ["args", "patch"]) || c["patch"] || %{}, @topic_keys)

    case AccessEnvelope.check(topic, patch, @topic_keys) do
      {:error, msg} ->
        {err("topic_settings: " <> msg), st}

      :ok ->
        all = Map.get(st, :topic_settings, %{})
        cur = all[topic] || %{}
        from = Map.new(Map.keys(patch), &{&1, cur[&1]})
        all = Map.put(all, topic, Map.merge(cur, patch))
        st = Map.put(st, :topic_settings, all)
        st = SettingsCache.put(st, topic, all, patch)

        Effects.publish(
          st,
          %{"id" => topic, "topic" => topic},
          "topic.settings_changed",
          reject_nil(%{"patch" => patch, "from" => from, "actor" => c["actor"] || "human", "via" => c["via"]})
        )

        {ok(%{"topic" => topic, "settings" => all[topic]}), st}
    end
  end
end
