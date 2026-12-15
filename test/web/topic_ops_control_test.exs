defmodule PoliankaWeb.TopicOpsControlTest do
  @moduledoc "The topic menu's Merge, move or undo…: merge type-ahead, the Move folder browser and the Undo list."
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias PoliankaWeb.Controls.{MoveBrowser, TopicOps}

  @home "/h"
  @pi "/h/projects/pi"

  defmodule Acts do
    @tree %{
      "/h" => ["projects"],
      "/h/projects" => ["pi"],
      "/h/projects/pi" => ["jcode", "notes", "topic-a", "zeta"],
      "/h/projects/pi/notes" => [],
      "/h/projects/pi/zeta" => []
    }
    @tags %{
      "/h/projects/pi/jcode" => "other",
      "/h/projects/pi/topic-a" => "own",
      "/h/projects" => "holds",
      "/h/projects/pi" => "holds"
    }

    def topic_move_browse("t1", dir, _opts) do
      dir = if dir in [nil, ""], do: "/h/projects/pi", else: dir
      names = Map.get(@tree, dir, [])

      folders =
        for n <- names, p = Path.join(dir, n), do: %{"name" => n, "path" => p, "tag" => Map.get(@tags, p, "free")}

      {:ok,
       %{
         "dir" => dir,
         "folder" => "/h/projects/pi/topic-a",
         "exists" => Map.has_key?(@tree, dir),
         "parent" => if(dir == "/", do: nil, else: Path.dirname(dir)),
         "crumbs" => [%{"name" => "Home", "path" => "/h"}],
         "folders" => folders,
         "shortcuts" => [
           %{"label" => "Home", "path" => "/h", "kind" => "home", "access" => "lili"},
           %{"label" => "pi", "path" => "/h/projects/pi", "kind" => "root", "access" => "granted"},
           %{"label" => "Recent: ops", "path" => "/h/ops", "kind" => "recent", "access" => "manager"}
         ],
         "others" => ["/h/projects/pi/jcode"]
       }}
    end

    def topic_move_preview("t1", to) do
      blockers =
        cond do
          to == "/h/projects/pi/topic-a" -> ["same_folder"]
          to == "/h/projects/pi/zeta/topic-a" -> ["target_exists"]
          String.starts_with?(to, "/h/projects/pi/notes/busy") -> ["live_sessions"]
          true -> []
        end

      need =
        if String.starts_with?(to, "/h/projects/pi"), do: nil, else: %{"dir" => Path.dirname(to), "route" => "lili"}

      plan = %{
        "op" => "move_folder",
        "topic" => "t1",
        "from" => "/h/projects/pi/topic-a",
        "to" => to,
        "worktrees" => ["w1", "w2"],
        "roots" => ["/h/projects/pi/topic-a/r"],
        "live_sessions" => if(blockers == ["live_sessions"], do: ["worker"], else: []),
        "needs_access" => need,
        "blockers" => blockers
      }

      {:ok, %{"plan" => plan, "hash" => "h:" <> to}}
    end

    def topic_move("t1", to, "h:" <> to) do
      send(:persistent_term.get(:topic_ops_test_pid), {:moved, to})
      {:ok, %{"to" => to}}
    end

    def topic_move(_, _, _), do: {:error, :plan_changed}

    def topic_move_request("t1", to, "h:" <> to) do
      send(:persistent_term.get(:topic_ops_test_pid), {:requested, to})
      {:ok, %{"ask" => "a_mv_1", "route" => "lili"}}
    end

    def topic_move_undo(_), do: {:error, :nothing_to_undo}

    def topic_merge_preview(into, "t1") do
      archived = into == "t3"

      plan = %{
        "op" => "merge",
        "from" => "t1",
        "into" => into,
        "from_name" => "alpha",
        "into_name" => if(archived, do: "old-land", else: "Landing-zone"),
        "events" => 12,
        "sessions" => 3,
        "watches" => 1,
        "live_sessions" => [],
        "blockers" => if(archived, do: ["target_archived"], else: [])
      }

      {:ok, %{"plan" => plan, "hash" => "m:" <> into}}
    end

    def topic_merge(into, "t1", "m:" <> into) do
      send(:persistent_term.get(:topic_ops_test_pid), {:merged, into})
      {:ok, %{}}
    end

    def topic_merge(_, _, _), do: {:error, :plan_changed}
    def topic_merges("t1", _), do: [%{"id" => "t4", "name" => "merged-one"}]

    def topic_merge_undo("t1", "t4") do
      send(:persistent_term.get(:topic_ops_test_pid), {:unmerged, "t4"})
      {:ok, %{}}
    end

    def topic_merge_undo(_, _), do: {:error, :not_merged}
  end

  @topics [
    %{id: "t1", slug: "alpha", status: "idle"},
    %{id: "t2", slug: "Landing-zone", status: "working"},
    %{id: "t3", slug: "old-land", status: "stopped", archived: true},
    %{id: "t_land9", slug: "misc", status: "idle"},
    %{id: "t5", slug: "beta", status: "idle"}
  ]

  setup do
    :persistent_term.put(:topic_ops_test_pid, self())
    :ok
  end

  defp ops(extra \\ %{}) do
    {:ok, s} = TopicOps.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = TopicOps.update(Map.merge(%{id: "tops", tid: "t1", actions: Acts, topics: @topics}, extra), s)
    s
  end

  defp ev(s, mod, name, p \\ %{}) do
    {:noreply, s} = mod.handle_event(name, p, s)
    s
  end

  defp html(mod, s), do: render_component(mod, Map.drop(s.assigns, [:__changed__, :myself, :flash]))

  defp browser do
    {:ok, s} = MoveBrowser.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, s} = MoveBrowser.update(%{id: "mv", tid: "t1", actions: Acts, parent: "tops", target: nil}, s)
    s
  end

  defp names(h),
    do: Regex.scan(~r/📁 ([^<]+)</u, h, capture: :all_but_first) |> List.flatten() |> Enum.map(&String.trim/1)

  describe "merge type-ahead" do
    test "typing lists the topics whose name or id holds the text, any case, with the match marked" do
      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_q", %{"q" => "LAND"})
      assert Enum.map(TopicOps.hits(@topics, "t1", "land"), & &1.id) == ["t2", "t3", "t_land9"]
      assert Enum.map(TopicOps.hits(@topics, "t1", "LAND"), & &1.id) == ["t2", "t3", "t_land9"]
      # the menu's own topic never shows
      refute Enum.any?(TopicOps.hits(@topics, "t1", "alp"), &(&1.id == "t1"))

      h = html(TopicOps, s)
      assert h =~ "<mark>Land</mark>" and h =~ "old-</span><mark>land</mark>"
      assert h =~ "t2 · working"
      refute h =~ "beta"
    end

    test "Enter picks the exact or first match; a click picks that topic; an unknown name says so" do
      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_go", %{"q" => "landing-zone"})
      assert s.assigns.preview.arg == "t2"
      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_pick", %{"id" => "t_land9"})
      assert s.assigns.preview.arg == "t_land9"
      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_go", %{"q" => "nowhere"})
      assert s.assigns.error == "no topic called nowhere" and s.assigns.preview == nil
      assert html(TopicOps, s) =~ "no topic called nowhere"
    end

    test "the preview reads in plain words; Confirm stays off while blocked and runs only the previewed plan" do
      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_pick", %{"id" => "t3"})
      h = html(TopicOps, s)
      refute h =~ "%{" or h =~ "=&gt;"
      assert h =~ "old-land is archived: unarchive it first."
      assert h =~ ~r/<button class="btn"[^>]*disabled[^>]*>Confirm/

      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_pick", %{"id" => "t2"})
      h = html(TopicOps, s)
      assert h =~ "Merges alpha into Landing-zone: 12 events, 3 sessions and 1 watch move over."
      refute h =~ ~r/<button class="btn"[^>]*disabled[^>]*>Confirm/
      s = ev(s, TopicOps, "confirm")
      assert_received {:merged, "t2"}
      assert s.assigns.note == "Merged." and s.assigns.preview == nil

      # a plan that changed after the preview is refused
      s = ops() |> ev(TopicOps, "open", %{"kind" => "merge"}) |> ev(TopicOps, "merge_pick", %{"id" => "t2"})
      s = %{s | assigns: Map.put(s.assigns, :preview, %{s.assigns.preview | hash: "stale"})}
      s = ev(s, TopicOps, "confirm")
      assert s.assigns.error =~ "changed since the preview"
      refute_received {:merged, _}
    end
  end

  describe "undo list" do
    test "one list: last rename, folder move, and each past merge" do
      s = ops() |> ev(TopicOps, "open", %{"kind" => "undo"})
      h = html(TopicOps, s)
      assert h =~ "↶ Undo last rename" and h =~ "↶ Undo folder move" and h =~ "↶ Undo merge of merged-one"
      s = ev(s, TopicOps, "undo_merge", %{"id" => "t4"})
      assert_received {:unmerged, "t4"}
      assert s.assigns.note == "Merge undone."
      s = ops() |> ev(TopicOps, "open", %{"kind" => "undo"}) |> ev(TopicOps, "undo_move")
      assert s.assigns.error =~ "nothing"
    end
  end

  describe "move folder browser" do
    test "starts where the folder is, enters a folder on click, Up goes back, the filter narrows" do
      s = browser()
      assert s.assigns.data["dir"] == @pi
      h = html(MoveBrowser, s)
      assert names(h) == ["jcode", "notes", "topic-a", "zeta"]
      assert h =~ "another topic&#39;s folder" and h =~ "no topic in it"
      assert h =~ "Start here" and h =~ "Recent: ops" and h =~ "access granted"
      assert h =~ ~s(placeholder="Type to filter folders...")

      s = ev(s, MoveBrowser, "cd", %{"path" => "#{@pi}/notes"})
      assert s.assigns.data["dir"] == "#{@pi}/notes"
      assert s.assigns.preview.plan["to"] == "#{@pi}/notes/topic-a"
      s = ev(s, MoveBrowser, "up")
      assert s.assigns.data["dir"] == @pi
      s = ev(s, MoveBrowser, "up") |> ev(MoveBrowser, "up")
      assert s.assigns.data["dir"] == @home and names(html(MoveBrowser, s)) == ["projects"]

      s = ev(s, MoveBrowser, "cd", %{"path" => @pi}) |> ev(MoveBrowser, "filter", %{"filter" => "OT"})
      assert names(html(MoveBrowser, s)) == ["notes"]
    end

    test "Create folder here adds the new name to the destination" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"}) |> ev(MoveBrowser, "mkdir")
      assert html(MoveBrowser, s) =~ ~s(name="folder")
      s = ev(s, MoveBrowser, "mkdir_save", %{"folder" => "a/b"})
      assert s.assigns.error =~ "without slashes"
      s = ev(s, MoveBrowser, "mkdir_save", %{"folder" => "land-reliability"})
      assert s.assigns.data["dir"] == "#{@pi}/notes/land-reliability"
      assert s.assigns.preview.plan["to"] == "#{@pi}/notes/land-reliability/topic-a"
      h = html(MoveBrowser, s)
      assert h =~ "New folder" and h =~ "land-reliability/topic-a"
      # the name in the new place can change too
      s = ev(s, MoveBrowser, "name", %{"name" => "renamed"})
      assert s.assigns.preview.plan["to"] == "#{@pi}/notes/land-reliability/renamed"
    end

    test "an existing path blocks the move and keeps Move folder off; another topic's folder is a fine place" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/zeta"})
      h = html(MoveBrowser, s)
      assert s.assigns.preview.plan["blockers"] == ["target_exists"]
      assert h =~ "Something already exists at" and h =~ ~r/id="mv-go"[^>]*disabled/

      h = html(MoveBrowser, browser())
      assert h =~ ~r/class="mvb-dir other"[^>]*phx-click="cd" phx-value-path="#{@pi}\/jcode"/
      refute h =~ ~r/class="mvb-dir other"[^>]*disabled/
      assert h =~ "another topic&#39;s folder" and not (h =~ "move inside it")

      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/jcode"})
      assert s.assigns.preview.plan["blockers"] == []
      assert s.assigns.preview.plan["to"] == "#{@pi}/jcode/topic-a"
      refute html(MoveBrowser, s) =~ ~r/id="mv-go"[^>]*disabled/
    end

    test "the changes panel lists the worktrees and project roots moving along; a running session blocks" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"})
      h = html(MoveBrowser, s)
      assert h =~ "What this move changes"
      assert h =~ "2 worktrees and 1 project root inside it move with it."
      assert h =~ "Topic folder:" and h =~ "Undo: in the Undo list"
      refute h =~ "%{"

      s = ev(s, MoveBrowser, "name", %{"name" => "busy"})
      h = html(MoveBrowser, s)
      assert s.assigns.preview.plan["blockers"] == ["live_sessions"]
      assert h =~ "worker" and h =~ ~r/id="mv-go"[^>]*disabled/
    end

    test "inside the topic's access Move folder runs the previewed plan; a changed plan is refused" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"})
      h = html(MoveBrowser, s)
      refute h =~ "Needs access" or h =~ "Request access"
      _ = ev(s, MoveBrowser, "confirm")
      assert_received {:moved, "/h/projects/pi/notes/topic-a"}
      assert_received {:phoenix, :send_update, _}

      stale = %{s | assigns: Map.put(s.assigns, :preview, %{s.assigns.preview | hash: "old"})}
      s = ev(stale, MoveBrowser, "confirm")
      refute_received {:moved, _}
      assert s.assigns.error =~ "changed since the preview"
      # the plan is checked again, so the button now carries the fresh hash
      assert s.assigns.preview.hash == "h:/h/projects/pi/notes/topic-a"
    end

    test "outside the topic's access: Needs access, and Request access & move replaces Move folder" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "/h/ops"})
      h = html(MoveBrowser, s)
      assert h =~ "Needs access: write to /h/ops"
      assert h =~ ~s(id="mv-req") and h =~ "Request access &amp; move"
      refute h =~ ~s(id="mv-go")
      s = ev(s, MoveBrowser, "request")
      assert_received {:requested, "/h/ops/topic-a"}
      refute_received {:moved, _}
      assert s.assigns.note =~ "Access card sent to Lili"
      assert html(MoveBrowser, s) =~ ~r/id="mv-req"[^>]*disabled/
    end
  end
end
