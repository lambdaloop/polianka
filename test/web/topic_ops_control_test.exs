defmodule PoliankaWeb.TopicOpsControlTest do
  @moduledoc "The topic menu's Move folder… popup and its Merge or undo…: merge type-ahead and the Undo list."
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
    test "one path at the top, a folder list: folders open on click, Up goes back, no tabs or chips" do
      s = browser()
      h = html(MoveBrowser, s)
      assert h =~ ~s(id="mv-at") and h =~ "/h/projects/pi"
      assert h =~ ~s(id="mv-type") and h =~ "type a path"
      refute h =~ ~s(id="mv-path") or h =~ "mvb-chip" or h =~ "Filter"
      assert names(h) == ["jcode", "notes", "topic-a", "zeta"]
      assert h =~ "another topic" and h =~ "this topic"
      assert h =~ ~s(id="mv-up") and h =~ ~r/id="mv-go"[^>]*>\s*Move here/

      s = ev(s, MoveBrowser, "cd", %{"path" => "#{@pi}/notes"})
      assert s.assigns.data["dir"] == "#{@pi}/notes"
      assert html(MoveBrowser, s) =~ "/h/projects/pi/notes"
      s = ev(s, MoveBrowser, "up")
      assert s.assigns.data["dir"] == @pi
      s = ev(s, MoveBrowser, "up") |> ev(MoveBrowser, "up")
      assert s.assigns.data["dir"] == @home and names(html(MoveBrowser, s)) == ["projects"]
    end

    test "type a path opens that folder; a folder not there yet becomes the new folder" do
      s = browser() |> ev(MoveBrowser, "typing")
      assert html(MoveBrowser, s) =~ ~s(id="mv-path")
      s = ev(s, MoveBrowser, "path", %{"path" => "#{@pi}/notes"})
      assert s.assigns.data["dir"] == "#{@pi}/notes" and s.assigns.new == nil
      s = ev(s, MoveBrowser, "path", %{"path" => "#{@pi}/notes/topic-b"})
      assert s.assigns.data["dir"] == "#{@pi}/notes" and s.assigns.new == "topic-b"
      s = ev(s, MoveBrowser, "path", %{"path" => "relative/x"})
      assert s.assigns.error =~ "/"
    end

    test "New folder names a folder inside the one shown, and Move here goes there" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/notes"}) |> ev(MoveBrowser, "mkdir")
      assert html(MoveBrowser, s) =~ ~s(name="folder")
      s = ev(s, MoveBrowser, "mkdir_save", %{"folder" => "a/b"})
      assert s.assigns.error =~ "without slashes"
      s = ev(s, MoveBrowser, "mkdir_save", %{"folder" => "land-reliability"})
      h = html(MoveBrowser, s)
      assert h =~ "notes/land-reliability" and h =~ "mvb-newtag"
      _ = ev(s, MoveBrowser, "go")
      assert_received {:moved, "/h/projects/pi/notes/land-reliability"}
    end

    test "a block is one red line and nothing moves" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/busy"}) |> ev(MoveBrowser, "go")
      refute_received {:moved, _}
      h = html(MoveBrowser, s)
      assert s.assigns.state == nil and h =~ ~s(class="mvb-err" role="alert") and h =~ "worker"

      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/topic-a"}) |> ev(MoveBrowser, "go")
      assert s.assigns.error == "The topic's folder is already here."
    end

    test "Move here on an existing folder (another topic's too) uses it; the toast offers Undo" do
      s = browser() |> ev(MoveBrowser, "cd", %{"path" => "#{@pi}/jcode"}) |> ev(MoveBrowser, "go")
      assert_received {:moved, "/h/projects/pi/jcode"}
      h = html(MoveBrowser, s)
      assert s.assigns.state == :moved and h =~ "mvb-toast" and h =~ "Folder now" and h =~ ~s(id="mv-undo")
      # while the toast shows, browsing does nothing
      assert ev(s, MoveBrowser, "cd", %{"path" => @pi}).assigns.state == :moved
      s = ev(s, MoveBrowser, "undo")
      assert_received :undone
      assert s.assigns.state == :undone and html(MoveBrowser, s) =~ "Back at"
    end

    test "a failed move says why and offers Retry; a changed plan says try again" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/fail"}) |> ev(MoveBrowser, "go")
      assert s.assigns.state == nil
      assert s.assigns.error =~ "Not moved" and s.assigns.retry == :move
      assert html(MoveBrowser, s) =~ ~s(id="mv-retry")
      s = ev(s, MoveBrowser, "drop_new") |> ev(MoveBrowser, "retry")
      assert_received {:moved, "/h/projects/pi/notes"}
      assert s.assigns.state == :moved
    end

    test "a move still running after the wait says so and can be checked again, never stuck" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "#{@pi}/notes/slow"}) |> ev(MoveBrowser, "go")
      assert s.assigns.state == :still
      h = html(MoveBrowser, s)
      assert h =~ "Still moving" and h =~ ~s(id="mv-check")
      s = ev(s, MoveBrowser, "check")
      assert s.assigns.state == :still and s.assigns.error =~ "Not there yet"
    end

    test "outside the topic's access, Move here sends the access card, named for the folder shown" do
      s = browser() |> ev(MoveBrowser, "path", %{"path" => "/h/ops/topic-a"}) |> ev(MoveBrowser, "go")
      assert_received {:requested, "/h/ops/topic-a"}
      refute_received {:moved, _}
      assert s.assigns.state == {:sent, "lili"} and html(MoveBrowser, s) =~ "Sent to Lili"
    end
  end
end
