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
      "/h/projects/pi/jcode" => [],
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
        "op" => if(to in ["/h/projects/pi/jcode", "/h/projects/pi/notes"], do: "use_folder", else: "move_folder"),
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

    def topic_move("t1", "/h/projects/pi/notes/fail" <> _, _), do: {:error, {:rename_failed, :eacces}}
    def topic_move("t1", "/h/projects/pi/notes/slow" <> _, _), do: {:error, :still_running}

    def topic_move("t1", to, "h:" <> to) do
      send(:persistent_term.get(:topic_ops_test_pid), {:moved, to})
      :persistent_term.put(:topic_ops_moved, true)
      {:ok, %{"to" => to}}
    end

    def topic_move(_, _, _), do: {:error, :plan_changed}

    def topic_move_request("t1", to, "h:" <> to) do
      send(:persistent_term.get(:topic_ops_test_pid), {:requested, to})
      {:ok, %{"ask" => "a_mv_1", "route" => "lili"}}
    end

    def topic_move_undo("t1") do
      if :persistent_term.get(:topic_ops_moved, false) do
        :persistent_term.erase(:topic_ops_moved)
        send(:persistent_term.get(:topic_ops_test_pid), :undone)
        {:ok, %{"to" => "/h/projects/pi/topic-a"}}
      else
        {:error, :nothing_to_undo}
      end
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
      :persistent_term.erase(:topic_ops_moved)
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

  describe "move folder dialog" do
    test "shows where the folder is and a path field; folders open on click, Up goes back, the filter narrows" do
      s = browser()
      assert s.assigns.data["dir"] == @pi
      h = html(MoveBrowser, s)
      assert h =~ ~s(class="mvb-from") and h =~ ~s(id="mv-path")
      assert names(h) == ["jcode", "notes", "topic-a", "zeta"]
      assert h =~ "another topic&#39;s folder" and h =~ "this topic"
      assert h =~ ~s(id="mv-up") and h =~ "Up one folder"

      s = ev(s, MoveBrowser, "cd", %{"path" => "#{@pi}/notes"})
      assert s.assigns.data["dir"] == "#{@pi}/notes"
      assert s.assigns.preview.plan["to"] == "#{@pi}/notes/topic-a"
      assert html(MoveBrowser, s) =~ "Moves the folder from"
      s = ev(s, MoveBrowser, "up")
      assert s.assigns.data["dir"] == @pi
      s = ev(s, MoveBrowser, "up") |> ev(MoveBrowser, "up")
      assert s.assigns.data["dir"] == @home and names(html(MoveBrowser, s)) == ["projects"]
    end

    test "typing a path in the field goes to its folder and plans the move there" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/topic-b"})
      assert s.assigns.data["dir"] == "#{@pi}/notes"
      assert s.assigns.preview.plan["to"] == "#{@pi}/notes/topic-b"
      s = ev(s, MoveBrowser, "path", %{"path" => "relative/x"})
      assert s.assigns.error =~ "/"
    end

    test "New folder here adds a folder to the destination" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"}) |> ev(MoveBrowser, "mkdir")
      assert html(MoveBrowser, s) =~ ~s(name="folder")
      s = ev(s, MoveBrowser, "mkdir_save", %{"folder" => "a/b"})
      assert s.assigns.error =~ "without slashes"
      s = ev(s, MoveBrowser, "mkdir_save", %{"folder" => "land-reliability"})
      assert s.assigns.data["dir"] == "#{@pi}/notes/land-reliability"
      assert s.assigns.preview.plan["to"] == "#{@pi}/notes/land-reliability/topic-a"
      assert html(MoveBrowser, s) =~ "land-reliability/topic-a"
    end

    test "an existing path, the topic's own folder and running sessions block with a clear line and Move off" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/zeta"})
      h = html(MoveBrowser, s)
      assert s.assigns.preview.plan["blockers"] == ["target_exists"]
      assert h =~ "A file is at" and h =~ ~r/id="mv-go"[^>]*disabled/

      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/busy"})
      assert s.assigns.preview.plan["blockers"] == ["live_sessions"]
      assert html(MoveBrowser, s) =~ ~r/id="mv-go"[^>]*disabled/

      h = html(MoveBrowser, browser())
      assert h =~ ~r/class="mvb-dir own"[^>]*disabled/
    end

    test "another topic's folder is a fine place" do
      h = html(MoveBrowser, browser())
      refute h =~ ~r/class="mvb-dir other"[^>]*disabled/
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/jcode"})
      assert s.assigns.preview.plan["blockers"] == []
      assert s.assigns.preview.plan["to"] == "#{@pi}/jcode/topic-a"
      refute html(MoveBrowser, s) =~ ~r/id="mv-go"[^>]*disabled/
    end

    test "Move folder runs the previewed plan, then shows where it went and an Undo that moves it back" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"}) |> ev(MoveBrowser, "confirm")
      assert_received {:moved, "/h/projects/pi/notes/topic-a"}
      assert s.assigns.state == :moved
      h = html(MoveBrowser, s)
      assert h =~ "Moved." and h =~ "notes/topic-a" and h =~ ~s(id="mv-undo")
      # while it shows the result, browsing does nothing
      assert ev(s, MoveBrowser, "cd", %{"path" => @pi}).assigns.state == :moved

      s = ev(s, MoveBrowser, "undo")
      assert_received :undone
      assert s.assigns.state == :undone and html(MoveBrowser, s) =~ "Back. The topic's folder"
    end

    test "Use this folder points the topic at an existing folder: nothing moves, and Undo points it back" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/jcode"})
      assert html(MoveBrowser, s) =~ ~s(id="mv-use")
      s = ev(s, MoveBrowser, "use")
      assert s.assigns.preview.plan["op"] == "use_folder" and s.assigns.preview.plan["to"] == "#{@pi}/jcode"
      h = html(MoveBrowser, s)
      assert h =~ "Nothing on disk moves" and h =~ ~r/id="mv-go"[^>]*>\s*Use this folder/
      s = ev(s, MoveBrowser, "confirm")
      assert_received {:moved, "/h/projects/pi/jcode"}
      h = html(MoveBrowser, s)
      assert s.assigns.state == :moved and h =~ "now uses" and h =~ "Nothing moved on disk"
      s = ev(s, MoveBrowser, "undo")
      assert_received :undone
      assert s.assigns.state == :undone
    end

    test "a failed move says why and offers Retry; a changed plan is checked again" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/fail"}) |> ev(MoveBrowser, "confirm")
      assert s.assigns.state == nil
      assert s.assigns.error =~ "The folder did not move" and s.assigns.retry == :move
      assert html(MoveBrowser, s) =~ ~s(id="mv-retry") and html(MoveBrowser, s) =~ ~s(role="alert")

      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"})
      stale = %{s | assigns: Map.put(s.assigns, :preview, %{s.assigns.preview | hash: "old"})}
      s = ev(stale, MoveBrowser, "confirm")
      refute_received {:moved, _}
      assert s.assigns.error =~ "changed since the check"
      assert s.assigns.preview.hash == "h:/h/projects/pi/notes/topic-a"
      _ = ev(s, MoveBrowser, "retry")
      assert_received {:moved, "/h/projects/pi/notes/topic-a"}
    end

    test "a move still running after the wait says so and can be checked again, never stuck" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/slow"}) |> ev(MoveBrowser, "confirm")
      assert s.assigns.state == :still
      h = html(MoveBrowser, s)
      assert h =~ "Still moving" and h =~ ~s(id="mv-check")
      s = ev(s, MoveBrowser, "check")
      assert s.assigns.state == :still and s.assigns.error =~ "not there yet"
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
