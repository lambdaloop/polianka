defmodule PoliankaWeb.Actions.TopicMove do
  @moduledoc """
  The Move folder browser behind the topic ⋯ menu, and the access card a move sends when its destination lies
  outside the topic's write access.

    * `browse/3` lists one folder's subfolders (another topic's folder is marked; a topic may move into or under it) and
      the shortcuts to start from: home, where the folder is now, the topic's project roots, the folders other
      topics live in. Reads the disk, writes nothing.
    * `request/4` re-runs the move preview, and when the plan still has the previewed hash, no blockers and a
      destination that needs access, appends one access card (`access.op` `"topic_move"`). Inside Lili's topic grant
      the card goes to the manager first (`route: "manager"`), else to Lili. The edge runs the move once the card is
      approved (`Polianka.Edge.Runtime.Restarts`); a decline moves nothing.
    * `merges/2` lists the topics merged into this one, for the Undo list.
  """
  alias Polianka.Topic
  alias PoliankaWeb.Actions.Admin
  alias PoliankaWeb.Actions.Cmd
  alias PoliankaWeb.Read

  @max_folders 300
  @max_recent 4

  @doc "One folder of the Move browser: `{:ok, map}` with dir, folder, exists, parent, crumbs, folders, shortcuts, others."
  def browse(tid, dir, opts \\ []),
    do: Admin.in_node(tid, {:topic_move_browse, dir, opts[:others]}, opts) || browse_here(tid, dir, opts)

  # on a machine the topic row (its folder) lives in the topic's node: the local read copy may not have it
  defp browse_here(tid, dir, opts) do
    with {:ok, row} <- Admin.topic_row(tid, opts) do
      folder = row["folder"] || ""
      others = opts[:others] || Admin.other_folders(tid, opts)
      dir = if dir in [nil, ""], do: start_dir(folder), else: Path.expand(dir)

      {:ok,
       %{
         "dir" => dir,
         "folder" => folder,
         "exists" => File.dir?(dir),
         "parent" => if(dir == "/", do: nil, else: Path.dirname(dir)),
         "crumbs" => crumbs(dir),
         "folders" => folders(dir, folder, others),
         "shortcuts" => shortcuts(tid, folder, others),
         "others" => others
       }}
    end
  end

  defp start_dir(""), do: home()
  # the browser opens on the topic's folder itself (Move here there is "already here", never its parent)
  defp start_dir(folder), do: folder

  defp home, do: System.user_home() || "/"

  # Home › projects › pi: the path from home (or from / when outside it), each step clickable
  defp crumbs(dir) do
    h = home()
    {base, rest} = if Topic.Ops.inside?(dir, h), do: {h, Path.relative_to(dir, h)}, else: {"/", dir}
    parts = rest |> Path.split() |> Enum.reject(&(&1 in ["/", "."]))
    first = %{"name" => if(base == "/", do: "/", else: "Home"), "path" => base}

    {list, _} =
      Enum.map_reduce(parts, base, fn p, acc ->
        path = Path.join(acc, p)
        {%{"name" => p, "path" => path}, path}
      end)

    [first | list]
  end

  defp folders(dir, own, others) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.sort()
        |> Enum.map(&Path.join(dir, &1))
        |> Enum.filter(&File.dir?/1)
        |> Enum.take(@max_folders)
        |> Enum.map(&%{"name" => Path.basename(&1), "path" => &1, "tag" => tag(&1, own, others)})

      _ ->
        []
    end
  end

  # "own": the topic's folder itself; "other": another topic's folder (or inside one); "holds": has one inside
  defp tag(path, own, others) do
    cond do
      path == own -> "own"
      Enum.any?(others, &Topic.Ops.inside?(path, &1)) -> "other"
      Enum.any?([own | others], &Topic.Ops.inside?(&1, path)) -> "holds"
      true -> "free"
    end
  end

  defp shortcuts(tid, folder, others) do
    roots = Polianka.ProjectRoots.for_topic(tid)
    here = if folder != "", do: [%{"label" => "Where it is now", "path" => Path.dirname(folder), "kind" => "here"}]
    root_cuts = Enum.map(roots, &%{"label" => Path.basename(&1), "path" => &1, "kind" => "root"})

    recent =
      others
      |> Enum.map(&Path.dirname/1)
      |> Enum.uniq()
      |> Enum.take(@max_recent)
      |> Enum.map(&%{"label" => "Recent: " <> Path.basename(&1), "path" => &1, "kind" => "recent"})

    ([%{"label" => "Home", "path" => home(), "kind" => "home"}] ++ List.wrap(here) ++ root_cuts ++ recent)
    |> Enum.uniq_by(& &1["path"])
    |> Enum.map(&Map.put(&1, "access", Atom.to_string(Admin.move_access(tid, Path.join(&1["path"], "x")))))
  end

  @doc """
  Ask for the access a previewed move needs; the move runs when the card is approved. `{:ok, %{"ask", "route"}}`,
  `{:error, :plan_changed}`, `{:error, {:blocked, blockers}}` or `{:error, :no_access_needed}` (move it directly).
  """
  def request(tid, to, hash, opts \\ []),
    do: Admin.in_node(tid, {:topic_move_request, to, hash}, opts) || request_here(tid, to, hash, opts)

  defp request_here(tid, to, hash, opts) do
    with {:ok, plan, need} <- needing(tid, to, hash, opts),
         {:ok, row} <- Admin.topic_row(tid, opts),
         root when is_binary(root) <- row["root_session"] || {:error, "this topic has no manager to carry the move"} do
      ask = card(row, root, plan, hash, need)
      ev = %{"type" => "ask.created", "node" => root, "takeaway" => ask["takeaway"], "payload" => ask}

      case Cmd.safe(fn -> Topic.append(tid, [ev], Read.timeout(opts)) end) do
        {:ok, _} -> {:ok, %{"ask" => ask["id"], "route" => need["route"]}}
        {:error, e} -> {:error, e}
        other -> {:error, other}
      end
    end
  end

  defp needing(tid, to, hash, opts) do
    with {:ok, %{"plan" => plan, "hash" => now}} <- Admin.topic_move_preview(tid, to, opts),
         :ok <- if(now == hash, do: :ok, else: {:error, :plan_changed}),
         :ok <- if(plan["blockers"] == [], do: :ok, else: {:error, {:blocked, plan["blockers"]}}),
         %{} = need <- plan["needs_access"] || {:error, :no_access_needed},
         do: {:ok, plan, need}
  end

  defp card(row, root, plan, hash, need) do
    name = row["name"] || row["id"]
    who = if need["route"] == "manager", do: "the manager (inside your topic grant)", else: "you"

    %{
      "id" => "a_mv_" <> Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false),
      "node" => root,
      "session" => root,
      "status" => "open",
      "created_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "kind" => "question",
      "takeaway" => String.slice("Move the folder of #{name} into #{need["dir"]}?", 0, 200),
      "body" =>
        "The topic #{name} asks to move its folder from #{plan["from"]} to #{plan["to"]}. " <>
          "Writing to #{need["dir"]} is not granted to this topic. Allow runs the move (answered by #{who}); " <>
          "Deny leaves the folder where it is.",
      "options" => [
        %{"id" => "allow", "label" => "Allow and move", "description" => "move the folder now; undoable"},
        %{"id" => "deny", "label" => "Deny", "description" => "nothing moves"}
      ],
      "blocking" => false,
      "allow_free_text" => false,
      "irreversible_class" => "access",
      "auto_assume" => false,
      "access" =>
        Map.merge(
          %{
            "op" => "topic_move",
            "session" => root,
            "session_name" => "manager",
            "topic" => row["id"],
            "from" => plan["from"],
            "to" => plan["to"],
            "dir" => need["dir"],
            "hash" => hash
          },
          if(need["route"] == "manager", do: %{"route" => "manager"}, else: %{})
        )
    }
  end

  @doc "Topics merged into `tid` (the Undo list), as maps with id and name."
  def merges(tid, opts \\ []) do
    case Read.topics(opts) do
      {:ok, l} ->
        for %{id: id} = t <- l,
            id != tid,
            {:ok, r} <- [Admin.topic_row(id, opts)],
            r["merged_into"] == tid,
            do: %{"id" => id, "name" => t[:slug] || r["name"] || id}

      _ ->
        []
    end
  end
end
