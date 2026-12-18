defmodule PoliankaWeb.Actions.Admin do
  @moduledoc """
  Access, grants, command resend, replay and topic rename.
  """
  alias Polianka.EventStore.Reader
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Topic
  alias Polianka.Topic.{Merge, Move, Ops}
  alias Polianka.TopicLink.MetaRec
  alias PoliankaWeb.Actions.Access
  alias PoliankaWeb.Actions.Cmd
  alias PoliankaWeb.Actions.Grants
  alias PoliankaWeb.Read
  alias PoliankaWeb.Read.Select

  @doc """
  Change a session's access (TS /api/nodes/{nid}/access, D51): `set_access {node, access, confirm_widen}`. The manager's
  access is fixed (`{:refused, _}`); a widening without `confirm_widen: true` is `{:confirm_needed, msg, widens}`.
  """
  @spec set_access(String.t(), map | String.t(), keyword) ::
          PoliankaWeb.Actions.cmd_result() | {:error, {:confirm_needed, String.t(), [String.t()]}}
  def set_access(nid, access, opts \\ []) do
    with {:ok, s} <- Read.node(nid, opts) do
      acc = Access.arg(access)
      confirm = opts[:confirm_widen] == true
      wide = if acc, do: Access.widens(Cmd.dec(s["access"]), acc), else: []

      cond do
        s["is_root"] in [true, 1] ->
          {:error, {:refused, "the manager's access is fixed (read-only)"}}

        acc == nil ->
          {:error, {:bad_arg, "access must be an Access object"}}

        wide != [] and not confirm ->
          {:error, {:confirm_needed, "widens access (#{Enum.join(wide, "; ")}): confirm first", wide}}

        true ->
          Cmd.cmd(s["topic"], nid, "set_access", %{"node" => nid, "access" => acc, "confirm_widen" => confirm}, opts)
      end
    end
  end

  @doc """
  Change one per-session setting (`"access"` | `"pace"` | `"plan"`, see `Polianka.Settings`): `set_settings {node, setting, value}`.
  Pace and Plan change at once and restart nothing. Access follows `set_access/3`: a widening without `confirm_widen: true` is
  `{:confirm_needed, msg, widens}`, a narrowing applies at once. The manager's settings are fixed.
  """
  @spec set_settings(String.t(), String.t(), term, keyword) ::
          PoliankaWeb.Actions.cmd_result() | {:error, {:confirm_needed, String.t(), [String.t()]}}
  def set_settings(nid, setting, value, opts \\ []) do
    with {:ok, s} <- Read.node(nid, opts),
         {:ok, v} <- check_setting(setting, value) do
      decide_settings(s, nid, setting, v, opts)
    end
  end

  defp check_setting(setting, value) do
    case Polianka.Settings.check(setting, value) do
      {:error, msg} -> {:error, {:bad_arg, msg}}
      ok -> ok
    end
  end

  defp decide_settings(s, nid, setting, v, opts) do
    wide = settings_widens(s, setting, v)

    cond do
      s["is_root"] in [true, 1] ->
        {:error, {:refused, "the manager's settings are fixed"}}

      v == Polianka.Settings.of_row(s)[setting] ->
        {:ok, %{"unchanged" => true}}

      wide != [] and opts[:confirm_widen] != true ->
        {:error, {:confirm_needed, "widens access (#{Enum.join(wide, "; ")}): confirm first", wide}}

      true ->
        args = %{"node" => nid, "setting" => setting, "value" => v, "confirm_widen" => opts[:confirm_widen] == true}
        Cmd.cmd(s["topic"], nid, "set_settings", args, opts)
    end
  end

  # what an Access change would widen (nothing for Pace and Plan)
  defp settings_widens(s, "access", tags) do
    declared = Cmd.dec(s["access"]) || %{}
    new = Polianka.Settings.apply_access(declared, tags, Cmd.dec(s["settings_stash"]) || %{})
    Access.widens(declared, new)
  end

  defp settings_widens(_s, _setting, _v), do: []

  @doc """
  One-tap grant from a suggestion (TS /api/grants/allow): `class` (action → topic_action), a narrow `scope`
  (hosts / remotes / paths / actions; never `any` or a regex), `when` "24h" | "topic". `grant {op: create}` to the root.
  """
  @spec allow_grant(String.t(), String.t(), map | String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def allow_grant(tid, cls, scope, w, opts \\ []) do
    cls = if cls == "action", do: "topic_action", else: cls

    raw = decode_scope(scope)

    cond do
      cls == "tracked_code" ->
        {:error, :tracked_code_not_grantable}

      cls not in Grants.classes() ->
        {:error, {:bad_arg, "class must be " <> Enum.join(Grants.classes(), "|")}}

      w not in ~w(24h topic) ->
        {:error, {:bad_arg, "when must be 24h|topic"}}

      not is_map(raw) or raw["any"] not in [nil, false] or raw["cmd_regex"] not in [nil, ""] ->
        {:error,
         {:grant_scope_too_broad, "only a narrow scope (hosts, remotes, paths, actions) can be allowed in one tap"}}

      true ->
        sc = for k <- Grants.narrow_keys(), raw[k] not in [nil, "", []], into: %{}, do: {k, Grants.split(raw[k])}

        case Grants.scope_problem(sc) do
          nil -> Cmd.root_cmd(tid, "grant", suggestion_grant_args(cls, sc, w), opts)
          p -> {:error, {:grant_scope_too_broad, p}}
        end
    end
  end

  defp decode_scope(scope) when is_binary(scope) do
    case JSON.decode(scope) do
      {:ok, m} -> m
      _ -> nil
    end
  end

  defp decode_scope(scope), do: scope

  defp suggestion_grant_args(cls, sc, w) do
    allows = Grants.describe(cls, sc)

    %{
      "op" => "create",
      "d12_class" => cls,
      "scope" => sc,
      "via" => "suggestion",
      "allows" => allows,
      "when" => w,
      "note" => "#{allows} (allowed from a suggestion, until revoked)"
    }
  end

  @doc """
  "Manager runs actions without a tap": one human `topic_action` grant covering EVERY action of the topic (`scope.actions ["*"]`),
  `w` = "24h" | "7d" | "topic" (until revoked). Only a human UI call reaches here (the root refuses a non-human `grant` actor); the
  runs it covers are still health-checked, roll back and are audited with Undo. Revoke = `revoke_policy/2`.
  """
  @spec allow_all_actions(String.t(), String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def allow_all_actions(tid, w, opts \\ []) do
    # grants never expire: the old 24h / 7d answers are accepted and mean "until revoked"
    if w in ["24h", "7d", "topic"] do
      args = %{
        "op" => "create",
        "d12_class" => "topic_action",
        "scope" => %{"actions" => ["*"]},
        "via" => "settings",
        "when" => "topic",
        "allows" => "run any action without asking",
        "note" => "manager runs actions without a tap (until revoked)"
      }

      Cmd.root_cmd(tid, "grant", args, opts)
    else
      {:error, {:bad_arg, "when must be 24h|7d|topic"}}
    end
  end

  @doc """
  Create a grant from the form (TS /api/topics/{tid}/grants). With `"d12_class"` (data_delete | publish | upload):
  `grant {op: create}` to the root (scope from `scope` / `paths` / `hosts` / `remotes` / `cmd_regex`, optional
  `expires_at`, `max_uses`, `note`). Without: a non-D12 allow policy appended to the ledger.
  """
  @spec create_grant(String.t(), map, keyword) :: PoliankaWeb.Actions.cmd_result()
  def create_grant(tid, b, opts \\ []) when is_map(b) do
    case b["d12_class"] do
      "tracked_code" ->
        {:error, :tracked_code_not_grantable}

      cls when cls in ~w(data_delete publish upload) ->
        create_d12_grant(tid, cls, b, opts)

      nil ->
        Cmd.ledger_cmd(tid, "append", allow_policy_entry(tid, b), opts)

      _ ->
        {:error, {:bad_arg, "d12_class must be data_delete|publish|upload"}}
    end
  end

  defp create_d12_grant(tid, cls, b, opts) do
    sc = form_grant_scope(b)

    case Grants.scope_problem(sc) do
      nil ->
        args = %{"op" => "create", "d12_class" => cls, "scope" => sc, "note" => b["note"] || "", "via" => "form"}
        args = if b["expires_at"] not in [nil, ""], do: Map.put(args, "expires_at", b["expires_at"]), else: args

        case if(b["max_uses"] in [nil, ""], do: :none, else: Cmd.to_int(b["max_uses"])) do
          :none -> Cmd.root_cmd(tid, "grant", args, opts)
          n when is_integer(n) and n > 0 -> Cmd.root_cmd(tid, "grant", Map.put(args, "max_uses", n), opts)
          _ -> {:error, {:bad_arg, "max_uses must be a positive whole number"}}
        end

      p ->
        {:error, {:grant_scope_too_broad, p}}
    end
  end

  defp form_grant_scope(b) do
    sc = if is_map(b["scope"]), do: Map.take(b["scope"], ~w(paths hosts remotes actions cmd_regex any)), else: %{}

    sc =
      Enum.reduce(~w(paths hosts remotes), sc, fn k, a ->
        if b[k] not in [nil, "", []], do: Map.put(a, k, Grants.split(b[k])), else: a
      end)

    if b["cmd_regex"] not in [nil, ""], do: Map.put(sc, "cmd_regex", b["cmd_regex"]), else: sc
  end

  defp allow_policy_entry(tid, b) do
    text = (b["text"] || b["note"] || "allowed") |> to_string() |> String.split() |> Enum.join(" ")
    m = for k <- ~w(class cmd_regex path_glob), b[k] not in [nil, ""], into: %{}, do: {k, b[k]}

    f = %{
      "effect" => "allow",
      "match" => m,
      "enforce" => if(m == %{}, do: "prompt", else: "code"),
      "verbatim" => text
    }

    %{
      "kind" => "entry",
      "type" => "policy",
      "topic" => tid,
      "text" => text,
      "body" => nil,
      "tags" => [],
      "status" => "active",
      "fields" => f
    }
    |> Map.merge(Cmd.by_human())
  end

  @doc "Resend a command (TS /api/commands/{cid}/resend): same node, op and args, no idem_key. Needs `topic:`."
  @spec resend_command(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def resend_command(cid, opts \\ []) do
    with {:ok, tid} <- Cmd.need_topic(opts),
         {:ok, %{} = c} <- Cmd.safe(fn -> Topic.get_command(tid, cid, Read.timeout(opts)) end) |> found() do
      # R4: a resend keeps the stored command's actor (an agent command is never laundered into a human one)
      Cmd.cmd(
        tid,
        c["node"],
        c["op"],
        c["args"] || %{},
        opts |> Keyword.delete(:idem_key) |> Keyword.put(:actor, replay_actor(c["actor"]))
      )
    end
  end

  @doc """
  Send a failed, dead or expired command again under the same id (the Resend of a message bubble). Unlike
  `resend_command/2` it makes no new command, so the bubble and the log stay one message. Needs `topic:`.
  """
  @spec retry_command(String.t(), keyword) :: PoliankaWeb.Actions.cmd_result()
  def retry_command(cid, opts \\ []) do
    with {:ok, tid} <- Cmd.need_topic(opts),
         {:ok, %{"id" => id}} <- Cmd.safe(fn -> Topic.retry_command(tid, cid, Read.timeout(opts)) end) |> found() do
      {:ok, id}
    end
  end

  @doc false
  def replay_actor(a) when is_binary(a) and a != "", do: a
  def replay_actor(_), do: "agent"

  defp found({:ok, %{} = c}), do: {:ok, c}
  defp found({:ok, _}), do: {:error, :not_found}
  defp found({:error, _} = e), do: e
  defp found(nil), do: {:error, :not_found}
  defp found(other), do: {:error, other}

  @doc """
  Rename a topic (hub-side like TS rename.py: a `topic.renamed` event, never sent to the root). Names are slugs
  (`[a-z0-9-]`, max 40); `{:error, :empty_name}` / `{:error, {:name_taken, tid}}`. Returns `{:ok, %{"name", "title", "from"}}`.
  With the `topic_meta` switch `new` the rename is a `topic_meta` wanted version instead and the reply has
  `"pending" => true` and its `"version"` (opts `:records_store`, `:writer`; `direct: true` is the hub's apply).
  """
  @spec rename_topic(String.t(), String.t(), keyword) :: {:ok, map} | {:error, term}
  def rename_topic(tid, new_name, opts \\ []) do
    raw = String.trim(new_name || "")
    name = topic_slug(raw)

    with {:ok, ts} <- Read.table(tid, "topics", opts),
         %{} = row <- Enum.find(ts, &(&1["id"] == tid)) || {:error, :not_found} do
      old = row["name"]
      old_title = row["title"] || ""
      taken = taken_topic_name(name, tid, opts)

      cond do
        name == "" ->
          {:error, :empty_name}

        name == old ->
          {:ok, %{"topic" => tid, "name" => old, "title" => old_title, "from" => old, "unchanged" => true}}

        taken ->
          {:error, {:name_taken, taken}}

        true ->
          # lane H: the hub applies it from a wanted version (`MetaRec.route/1`)
          case MetaRec.route(opts) do
            {:record, store} -> MetaRec.want_reply(store, tid, row, name, opts)
            :direct -> append_rename(tid, row, name, raw != name, opts)
          end
      end
    end
  end

  @undo_window 200

  @doc """
  Dry run of undoing the last rename: `{:ok, %{"plan", "hash"}}`, the plan's `to` is the name it goes back to.
  Apply it with `undo_rename/3` and the same hash; `{:error, :plan_changed}` when the topic moved on since.
  """
  def undo_rename_preview(tid, opts \\ []) do
    with {:ok, ts} <- Read.table(tid, "topics", opts),
         %{} = row <- Enum.find(ts, &(&1["id"] == tid)) || {:error, :not_found},
         {:ok, events} <-
           Reader.of_type(Topic.Store.name(tid), tid, "topic.renamed", @undo_window, Read.timeout(opts)) do
      case Ops.rename_undo_plan(tid, row["name"], events) do
        {:ok, plan} -> {:ok, %{"plan" => plan, "hash" => Ops.plan_hash(plan)}}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Undo the last rename, only if the previewed plan (`hash` from `undo_rename_preview/2`) is still the plan."
  def undo_rename(tid, hash, opts \\ []) do
    with {:ok, %{"plan" => plan, "hash" => now}} <- undo_rename_preview(tid, opts) do
      if now == hash,
        do: rename_topic(tid, plan["to"], Keyword.put(opts, :undo_of, plan["undo_of"])),
        else: {:error, :plan_changed}
    end
  end

  @doc """
  Dry run of merging topic `from_tid` into `into_tid`: `{:ok, %{"plan", "hash"}}`. The plan's `"blockers"` must be
  empty before a merge may run. Read-only.
  """
  def topic_merge_preview(into_tid, from_tid, opts \\ []) do
    with {:ok, a} <- topic_row(into_tid, opts),
         {:ok, b} <- topic_row(from_tid, opts) do
      sessions = rows(from_tid, "sessions", opts)

      facts = %{
        b_sessions: sessions,
        b_watches: rows(from_tid, "watches", opts),
        b_events: Reader.last_seq(Topic.store_name(), from_tid) || 0
      }

      plan = Ops.merge_plan(a, b, facts)
      {:ok, %{"plan" => plan, "hash" => Ops.plan_hash(plan)}}
    end
  end

  @doc """
  Dry run of moving a topic's folder to `to`: `{:ok, %{"plan", "hash"}}`, with the worktrees and project roots that
  follow it and the `"blockers"` that stop it. Reads the disk (stat, listing), writes nothing.
  """
  def topic_move_preview(tid, to, opts \\ []),
    do: in_node(tid, {:topic_move_preview, to}, opts) || move_preview_here(tid, to, opts)

  defp move_preview_here(tid, to, opts) do
    with {:ok, row} <- topic_row(tid, opts) do
      to = Path.expand(to || "")
      from = row["folder"] || ""

      facts = %{
        sessions: rows(tid, "sessions", opts),
        to_kind: kind(to),
        same_device: same_device(from, to),
        other_folders: other_folders(tid, opts),
        worktrees: list_dir(Path.join(from, "dev/worktrees")),
        roots: roots_under(row, from),
        access: move_access(tid, to)
      }

      plan = Ops.move_plan(row, to, facts)
      {:ok, %{"plan" => plan, "hash" => Ops.plan_hash(plan)}}
    end
  end

  @doc """
  Merge `from_tid` into `into_tid`, only if the previewed plan (`hash` from `topic_merge_preview/3`) is still the plan
  and it has no blockers. Backs up the event store first, copies the events, then archives the source (its page redirects).
  """
  def topic_merge(into_tid, from_tid, hash, opts \\ []) do
    with {:ok, %{"plan" => plan, "hash" => now}} <- topic_merge_preview(into_tid, from_tid, opts),
         :ok <- plan_ok(plan, now, hash),
         {:ok, res} <- Merge.run(into_tid, from_tid, ctx(opts)),
         {:ok, _} <- PoliankaWeb.ExtHttp.Ops.archive_topic(from_tid, true, "human", "web") do
      {:ok, Map.put(res, "into", into_tid)}
    else
      {:error, _, _} = e -> {:error, e}
      other -> other
    end
  end

  @doc "Undo a finished merge of `from_tid` into `into_tid`: its events leave the target and the source is restored."
  def topic_merge_undo(into_tid, from_tid, opts \\ []) do
    with {:ok, res} <- Merge.undo(into_tid, from_tid, ctx(opts)),
         {:ok, _} <- PoliankaWeb.ExtHttp.Ops.unarchive_topic(from_tid, "human", "web") do
      {:ok, res}
    else
      {:error, _, _} = e -> {:error, e}
      other -> other
    end
  end

  @doc """
  Move the topic's folder to `to`, only if the previewed plan (`hash` from `topic_move_preview/3`) is still the plan and
  has no blockers. Project roots inside the old folder follow.
  """
  def topic_move(tid, to, hash, opts \\ []),
    do: in_node(tid, {:topic_move, to, hash}, opts) || move_here(tid, to, hash, opts)

  defp move_here(tid, to, hash, opts) do
    with {:ok, %{"plan" => plan, "hash" => now}} <- move_preview_here(tid, to, opts),
         :ok <- plan_ok(plan, now, hash),
         {:ok, res} <- move_or_use(tid, plan, ctx(opts)) do
      {:ok, res |> Map.put("roots", follow_roots(tid, res, opts)) |> Map.put("registry", follow_registry(tid, res))}
    end
  end

  # an existing folder is used as it is: nothing moves, so project roots stay where they are
  defp move_or_use(tid, %{"op" => "use_folder"} = p, ctx), do: Move.use(tid, p["from"], p["to"], ctx)
  defp move_or_use(tid, p, ctx), do: Move.run(tid, p["from"], p["to"], ctx)

  @doc "Undo the last folder move: the folder goes back and so do the project roots that followed it."
  def topic_move_undo(tid, opts \\ []),
    do: in_node(tid, {:topic_move_undo}, opts) || move_undo_here(tid, opts)

  defp move_undo_here(tid, opts) do
    with {:ok, res} <- Move.undo(tid, ctx(opts)) do
      {:ok, res |> Map.put("roots", follow_roots(tid, res, opts)) |> Map.put("registry", follow_registry(tid, res))}
    end
  end

  @doc """
  Point the machine's topic registry (index.json, what pjcode lists by folder) at the topic's folder row: what a move
  and its undo do, and how an entry left behind by an older move is put right. `{:ok, :updated | :unchanged | :absent}`.
  """
  def topic_registry_follow(tid, opts \\ []),
    do: in_node(tid, {:topic_registry_follow}, opts) || registry_follow_here(tid, opts)

  defp registry_follow_here(tid, opts) do
    case Read.table(tid, "topics", opts) do
      {:ok, ts} -> follow_registry(tid, %{"to" => Enum.find_value(ts, &(&1["id"] == tid && &1["folder"]))})
      err -> err
    end
  end

  # the registry is only rewritten for a topic it already lists (a topic on a topic node)
  defp follow_registry(tid, %{"to" => to}) when is_binary(to) and to != "" do
    case MachinePages.topics_dir() do
      dir when is_binary(dir) -> Polianka.TopicNode.Registry.follow(dir, tid, to)
      _ -> {:ok, :absent}
    end
  end

  defp follow_registry(_tid, _res), do: {:error, :no_folder}

  @doc false
  # On a machine serving the topic's pages this BEAM holds only a read copy: the move's checks, its event and its undo
  # run in the topic's node, which holds the topic database. nil: run here (`here: true` is the node's own call).
  def in_node(tid, op, opts) do
    with false <- opts[:here] == true,
         t when is_binary(t) <- Select.machine_topic(tid) do
      case MachinePages.call(t, op) do
        {:ok, res} ->
          res

        {:error, r} ->
          {:error,
           "the topic's node did not answer (#{inspect(r, limit: 5)}); open the topic to start it, then try again"}
      end
    else
      _ -> nil
    end
  end

  defp ctx(opts), do: %{actor: opts[:actor] || "human", via: opts[:via] || "web"}

  # writing into the destination's parent (or, for an existing folder the topic uses, that folder): inside the
  # topic's project roots, Lili's topic grant, or neither
  @doc false
  def move_access(tid, to) do
    grant = Polianka.TopicAccess.merged(tid)["write"] || []
    dir = if File.dir?(to), do: to, else: Path.dirname(to)
    Ops.move_access(dir, Polianka.ProjectRoots.for_topic(tid), grant)
  end

  defp plan_ok(plan, now, hash) do
    cond do
      now != hash -> {:error, :plan_changed}
      plan["blockers"] != [] -> {:error, {:blocked, plan["blockers"]}}
      true -> :ok
    end
  end

  # project roots that sat inside `from` now sit inside `to`; the list is written back as it was otherwise
  defp follow_roots(_tid, %{"mode" => "use"}, _opts), do: false
  defp follow_roots(tid, %{"from" => from, "to" => to}, opts), do: follow_roots(tid, from, to, opts)

  defp follow_roots(tid, from, to, opts) do
    with {:ok, row} <- topic_row(tid, opts),
         roots when roots != [] <- List.wrap(get_in(row, ["settings", "project_roots"])),
         true <- Enum.any?(roots, &(is_map(&1) and Ops.inside?(&1["path"], from))) do
      new =
        for e <- roots,
            do:
              if(is_map(e) and Ops.inside?(e["path"], from),
                do: %{
                  e
                  | "path" => to <> binary_part(e["path"], byte_size(from), byte_size(e["path"]) - byte_size(from))
                },
                else: e
              )

      match?({:ok, _}, PoliankaWeb.Actions.Topics.set_project_roots(tid, new, opts))
    else
      _ -> false
    end
  end

  @doc false
  def other_folders(tid, opts) do
    case Read.topics(opts) do
      {:ok, l} ->
        for %{id: id} <- l,
            id != tid,
            {:ok, r} <- [topic_row(id, opts)],
            r["folder"] not in [nil, ""],
            do: r["folder"]

      _ ->
        []
    end
  end

  defp roots_under(row, from) do
    for e <- List.wrap(get_in(row, ["settings", "project_roots"])),
        is_map(e),
        Ops.inside?(e["path"], from),
        do: e["path"]
  end

  @doc false
  def topic_row(tid, opts) do
    with {:ok, ts} <- Read.table(tid, "topics", opts) do
      case Enum.find(ts, &(&1["id"] == tid)) do
        nil -> {:error, :not_found}
        r -> {:ok, with_folder(r, tid)}
      end
    end
  end

  # a topic made before folders were recorded has a blank folder row: its registry entry (index.json) knows its cwd
  defp with_folder(%{"folder" => f} = r, _tid) when is_binary(f) and f != "", do: r

  defp with_folder(r, tid) do
    case registry_cwd(tid) do
      nil -> r
      cwd -> Map.put(r, "folder", cwd)
    end
  end

  defp registry_cwd(tid) do
    case MachinePages.topics_dir() do
      dir when is_binary(dir) ->
        case Polianka.TopicNode.Registry.read(dir) do
          %{^tid => %{"cwd" => c}} when is_binary(c) and c != "" -> Path.expand(c)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp rows(tid, table, opts) do
    case Read.table(tid, table, opts) do
      {:ok, l} -> l
      _ -> []
    end
  end

  defp kind(path) do
    case File.stat(path) do
      {:ok, %{type: :directory}} -> :dir
      {:ok, _} -> :file
      _ -> :missing
    end
  end

  # the target does not exist yet, so compare with its nearest existing parent
  defp same_device(from, to) do
    with {:ok, %{major_device: a, minor_device: b}} <- File.stat(from),
         {:ok, %{major_device: c, minor_device: d}} <- File.stat(existing_parent(to)) do
      {a, b} == {c, d}
    else
      _ -> nil
    end
  end

  defp existing_parent(path) do
    if path in ["/", "."] or File.exists?(path), do: path, else: existing_parent(Path.dirname(path))
  end

  defp list_dir(dir) do
    case File.ls(dir) do
      {:ok, l} -> Enum.sort(l)
      _ -> []
    end
  end

  defp topic_slug(raw) do
    raw
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9-]+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
    |> String.slice(0, 40)
  end

  defp taken_topic_name(name, tid, opts) do
    case Read.topics(opts) do
      {:ok, l} -> Enum.find_value(l, &(Map.get(&1, :name) == name and Map.get(&1, :id) != tid and Map.get(&1, :id)))
      _ -> nil
    end
  end

  defp append_rename(tid, row, name, slug_changed, opts) do
    old = row["name"]
    old_title = row["title"] || ""
    title = if old_title in ["", old], do: name, else: old_title
    t = Read.timeout(opts)
    undo_of = Keyword.get(opts, :undo_of)

    ev = %{
      "type" => "topic.renamed",
      "node" => row["root_session"],
      "takeaway" => if(undo_of, do: "rename undone: #{old} to #{name}", else: "renamed from #{old} to #{name}"),
      "payload" =>
        Map.merge(
          %{
            "topic" => tid,
            "from" => old,
            "to" => name,
            "title_from" => old_title,
            "title_to" => title,
            "actor" => "human",
            "via" => "web"
          },
          if(undo_of, do: %{"undo_of" => undo_of}, else: %{})
        )
    }

    case Cmd.safe(fn -> Topic.append(tid, [ev], t) end) do
      {:ok, _} ->
        {:ok, %{"topic" => tid, "name" => name, "title" => title, "from" => old, "slug_changed" => slug_changed}}

      {:error, e} ->
        {:error, e}

      other ->
        {:error, other}
    end
  end
end
