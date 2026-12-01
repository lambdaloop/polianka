defmodule PoliankaWeb.SidebarPrefsTest do
  # the prefs live in one ETS table + the event store's meta: serial
  use ExUnit.Case, async: false
  import Phoenix.LiveViewTest, only: [render_component: 2]
  alias PoliankaWeb.{Pics, SidebarPrefs}

  setup_all do
    PoliankaWeb.Fixtures.start_core()
    :ok
  end

  setup do
    SidebarPrefs.reset_cache()
    # start from a clean slate whatever an earlier test left behind
    for id <- SidebarPrefs.get().starred, do: SidebarPrefs.toggle_star(id)
    for tid <- Map.keys(SidebarPrefs.get().note), do: SidebarPrefs.set_note(tid, "")
    :ok
  end

  test "star toggles on and off in the order added" do
    assert %{starred: ["a"]} = SidebarPrefs.toggle_star("a")
    assert %{starred: ["a", "b"]} = SidebarPrefs.toggle_star("b")
    assert %{starred: ["b"]} = SidebarPrefs.toggle_star("a")
    SidebarPrefs.toggle_star("b")
  end

  test "a sentence is trimmed, squeezed, cut at 140 chars and removed when blank" do
    assert %{note: %{"t1" => "where to?"}} = SidebarPrefs.set_note("t1", "  where \n  to?  ")
    long = String.duplicate("x", 300)
    assert %{note: %{"t1" => n}} = SidebarPrefs.set_note("t1", long)
    assert String.length(n) == 140
    assert %{note: n2} = SidebarPrefs.set_note("t1", "   ")
    refute Map.has_key?(n2, "t1")
  end

  test "the topic menu's where-to item saves, reads back after a restart, and blank clears" do
    alias PoliankaWeb.Controls.{SessionMenu, SideMenu}
    {:ok, s0} = SideMenu.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})

    # the sidebar topic ⋯ opens the one topic menu (no separate where-to dialog any more)
    {:noreply, s} = SideMenu.handle_event("open_topic", %{"tid" => "t9", "name" => "Topic nine"}, s0)
    assert %{"topic" => "t9", "topic_name" => "Topic nine", "is_root" => true} = s.assigns.node
    assert_raise FunctionClauseError, fn -> SideMenu.handle_event("save_where", %{"text" => "x"}, s) end

    m = menu(s.assigns.node)
    assert render_menu(m) =~ "✎ Where to"
    {:noreply, m} = SessionMenu.handle_event("where", %{}, m)
    assert render_menu(m) =~ ~s(name="text") and render_menu(m) =~ ~s(maxlength="140")
    {:noreply, m} = SessionMenu.handle_event("where_save", %{"text" => "  ship  the\n editor  "}, m)
    refute m.assigns.show
    assert_received {:control_done, :where_to, "t9"}
    assert SidebarPrefs.topic_view(SidebarPrefs.get(), "t9").note == "ship the editor"

    # the save is a background write: wait until the store holds it, then a restart reads it back
    Polianka.TestWait.until(fn ->
      {:ok, v} = Polianka.Topic.store().meta_get(Polianka.Topic.store_name(), "sidebar:prefs")
      is_binary(v) and v =~ "ship the editor"
    end)

    SidebarPrefs.reset_cache()
    m = menu(s.assigns.node)
    assert render_menu(m) =~ "ship the editor"
    {:noreply, m} = SessionMenu.handle_event("where", %{}, m)
    assert render_menu(m) =~ ~s(value="ship the editor")

    {:noreply, _} = SessionMenu.handle_event("where_save", %{"text" => "  "}, m)
    assert SidebarPrefs.topic_view(SidebarPrefs.get(), "t9").note == nil
  end

  defp menu(node) do
    alias PoliankaWeb.Controls.SessionMenu
    {:ok, m} = SessionMenu.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, myself: nil}})
    {:ok, m} = SessionMenu.update(%{id: "sm", node: node, notify: self()}, m)
    m
  end

  defp render_menu(m),
    do:
      render_component(
        PoliankaWeb.Controls.SessionMenu,
        Map.drop(m.assigns, [:__changed__, :myself, :flash])
      )

  test "only a shipped picture can be chosen" do
    assert {:error, :unknown_picture} = SidebarPrefs.set_pic("t1", "characters/Nobody At All")
    assert {:error, :unknown_picture} = SidebarPrefs.set_pic("t1", "../../etc/passwd")
    [{set, _label, [name | _]} | _] = Pics.sets()
    id = set <> "/" <> name
    assert Pics.valid?(id)
    assert %{pic: %{"t1" => ^id}} = SidebarPrefs.set_pic("t1", id)
    assert %{pic_id: ^id, pic: "/static/pics/" <> _} = SidebarPrefs.topic_view(SidebarPrefs.get(), "t1")
  end

  test "B213: a picture or sentence for an empty or oversized topic id is refused" do
    [{set, _label, [name | _]} | _] = Pics.sets()
    id = set <> "/" <> name
    big = String.duplicate("t", 81)
    assert {:error, :bad_id} = SidebarPrefs.set_pic(big, id)
    assert {:error, :bad_id} = SidebarPrefs.set_pic("", id)
    assert {:error, :bad_id} = SidebarPrefs.set_note(big, "hello")
    refute Map.has_key?(SidebarPrefs.get().note, big)
    refute Map.has_key?(SidebarPrefs.get().pic, big)
  end

  test "a chosen picture that is no longer shipped falls back to the topic's default" do
    prefs = Map.put(SidebarPrefs.empty(), :pic, %{"t2" => "pixel-birds/Pigeon"})
    view = SidebarPrefs.topic_view(prefs, "t2")
    assert Pics.valid?(view.pic_id)
    assert view.pic_id == SidebarPrefs.topic_view(SidebarPrefs.empty(), "t2").pic_id
  end

  test "a topic with no chosen picture gets the same stable one every time" do
    a = SidebarPrefs.topic_view(SidebarPrefs.empty(), "topic-x")
    b = SidebarPrefs.topic_view(SidebarPrefs.empty(), "topic-x")
    assert a == b
    assert Pics.valid?(a.pic_id)
    assert a.note == nil
  end

  test "every picture file the picker offers exists and is served from /static/pics" do
    for {set, _l, names} <- Pics.sets(), name <- names do
      path = Path.join([Application.app_dir(:polianka, "priv"), "static", "pics", set, name <> ".png"])
      assert File.exists?(path), path
    end

    assert File.exists?(Path.join([Application.app_dir(:polianka, "priv"), "static", "pics", "LICENSE.txt"]))
  end

  test "starred, picture and sentence survive a restart (second device reads the store)" do
    [{set, _l, [name | _]} | _] = Pics.sets()
    id = set <> "/" <> name
    SidebarPrefs.toggle_star("s1")
    SidebarPrefs.set_pic("tp", id)
    SidebarPrefs.set_note("tp", "ship the sidebar")
    want = SidebarPrefs.get()

    # the write is asynchronous: wait until a cold read returns the same thing
    ok =
      Enum.any?(1..50, fn _ ->
        SidebarPrefs.reset_cache()
        got = SidebarPrefs.get()
        got == want || (Process.sleep(20) && false)
      end)

    assert ok

    assert %{starred: ["s1"], pic: %{"tp" => ^id}, note: %{"tp" => "ship the sidebar"}} =
             SidebarPrefs.get()

    SidebarPrefs.set_note("tp", "")
    SidebarPrefs.toggle_star("s1")
  end

  test "stored JSON survives a round trip and junk is dropped" do
    {:ok, p} = SidebarPrefs.decode(~s({"starred":["a",1,"a"],"watched":["w"],"pic":{"t":"x/y","u":3},"note":"nope"}))
    assert p == %{starred: ["a"], pic: %{"t" => "x/y"}, note: %{}}
    assert :error = SidebarPrefs.decode("not json")
  end

  test "a full note map refuses a new topic instead of answering ok" do
    on_exit(&SidebarPrefs.reset_cache/0)
    full = Map.new(1..2_000, &{"t#{&1}", "n"})
    :persistent_term.put({SidebarPrefs, :prefs}, %{starred: [], pic: full, note: full})

    assert {:error, :full} = SidebarPrefs.set_note("brand-new", "hello")

    assert {:error, :full} =
             SidebarPrefs.set_pic("brand-new", Pics.sets() |> hd() |> then(fn {s, _, [n | _]} -> s <> "/" <> n end))

    assert SidebarPrefs.get().note == full
  end

  test "changes reach every open page through PubSub" do
    Phoenix.PubSub.subscribe(Polianka.PubSub, SidebarPrefs.topic())
    SidebarPrefs.toggle_star("pubsub-1")
    assert_receive {:side_prefs, %{starred: ["pubsub-1"]}}
    SidebarPrefs.toggle_star("pubsub-1")
  end
end
