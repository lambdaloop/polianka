defmodule Polianka.CLI.OpenMovedTest do
  # architecture B5 (W11): a topic that lives on a node has no manager on the live node, so an old pjcode would
  # create a second topic of that name. The live node answers "moved" instead.
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open

  defmodule Api do
    def put(k, v), do: :persistent_term.put({__MODULE__, k}, v)
    def get(k, d \\ nil), do: :persistent_term.get({__MODULE__, k}, d)
    def sessions, do: get(:sessions, [])

    def handle(c),
      do:
        (
          put(:handled, [c | get(:handled, [])])
          %{"accepted" => true}
        )

    def info(_), do: nil

    def create(name, kw),
      do:
        (
          put(:created, {name, kw})
          {:error, "create refused in test"}
        )

    def moved(_slug, _cwd), do: get(:moved, :none)
    def moved_topic(t), do: get({:moved_topic, t}, :none)
    def topic_name(_), do: "polianka"
  end

  @row %{"topic" => "t_moved", "home" => "m1", "slug" => "proj", "cwd" => "/work"}

  setup do
    for k <- [:handled, :created, :moved, :sessions, {:moved_topic, "t_moved"}], do: :persistent_term.erase({Api, k})
    %{opts: [api: Api, wait_ms: 0]}
  end

  test "a moved topic is refused by open, attach and close with the moved text", %{opts: opts} do
    Api.put(:moved, {:ok, @row})
    text = "topic moved to m1, rerun pjcode (version #{Polianka.TopicLink.Owner.pjcode_version()})"

    assert {:error, "polianka: " <> ^text} = Open.run("proj", "/work", %{}, opts)
    assert {:error, "polianka: " <> ^text} = Open.attach("proj", "/work", "42", opts)
    assert {:error, "polianka: " <> ^text} = Open.close("proj", "/work", opts)
    assert Api.get(:created) == nil
    assert Api.get(:handled) == nil
  end

  test "owner tells a new pjcode where the topic lives", %{opts: opts} do
    Api.put(:moved, {:ok, @row})
    assert {:print, "topic_node\tt_moved\tm1"} = Open.owner("proj", "/work", opts)
  end

  # the window pauses the live manager rows of a moved topic and leaves them: the picker lists the topic by its
  # display name ("polianka") while the registry knows its slug ("jcode"), so the folder match finds the paused row
  test "a paused live manager of a moved topic answers moved, never attaches on the live node", %{opts: opts} do
    mgr = %{"id" => "s_1", "role" => "manager", "status" => "paused", "cwd" => "/work", "topic" => "t_moved"}
    Api.put(:sessions, [mgr])
    Api.put({:moved_topic, "t_moved"}, {:ok, @row})

    assert {:print, "topic_node\tt_moved\tm1"} = Open.owner("polianka", "/work", opts)
    assert {:print, "topic_node\tt_moved\tm1"} = Open.owner(nil, "/work", opts)
    assert {:error, "polianka: topic moved to m1" <> _} = Open.attach("polianka", "/work", "42", opts)
    assert {:error, "polianka: topic moved to m1" <> _} = Open.run("polianka", "/work", %{}, opts)
    assert Api.get(:handled) == nil
  end

  test "a live manager of a topic no node owns is still opened live", %{opts: opts} do
    mgr = %{"id" => "s_1", "role" => "manager", "status" => "paused", "cwd" => "/work", "topic" => "t_moved"}
    Api.put(:sessions, [mgr])
    assert {:print, "live"} = Open.owner("polianka", "/work", opts)
  end

  test "several node topics matching the folder or name are refused by name, never created again", %{opts: opts} do
    rows = [@row, %{@row | "topic" => "t_two", "slug" => "proj"}]
    Api.put(:moved, {:several, rows})
    assert {:error, text} = Open.run("proj", "/work", %{}, opts)
    assert text =~ "several topics in /work: proj, proj (run pjcode with no name and pick one)"
    assert {:error, _} = Open.run(nil, "/work", %{}, opts)
    refute {:print, "none"} == Open.owner("proj", "/work", opts)
    assert Api.get(:created) == nil
  end

  test "a slug no node owns is created as before", %{opts: opts} do
    assert {:print, "none"} = Open.owner("proj", "/work", opts)
    assert {:error, "polianka: creating topic proj: create refused in test"} = Open.run("proj", "/work", %{}, opts)
    assert {"proj", _} = Api.get(:created)
  end

  # the picker lists moved topics from the node registry by their registry slug: the paused live row of a moved topic
  # would add a second row of the same display name
  test "the live list leaves out moved topics", %{opts: opts} do
    moved = %{"id" => "s_1", "role" => "manager", "status" => "paused", "cwd" => "/work", "topic" => "t_moved"}
    here = %{"id" => "s_2", "role" => "manager", "status" => "running", "cwd" => "/work", "topic" => "t_here"}
    Api.put(:sessions, [moved, here])
    Api.put({:moved_topic, "t_moved"}, {:ok, @row})
    assert [%{topic: "t_here"}] = Open.list("/work", opts)
  end

  # a topic node's manager row keeps the slug it was opened with ("jcode") after a rename to "polianka": the new
  # name must still find it, not create a second topic
  test "a renamed topic is found by its new name while its manager row keeps the old slug", %{opts: opts} do
    mgr = %{
      "id" => "s_1",
      "role" => "manager",
      "status" => "running",
      "cwd" => "/work",
      "topic" => "t_1",
      "slug" => "jcode"
    }

    Api.put(:sessions, [mgr])
    assert {:print, "live"} = Open.owner("polianka", "/work", opts)
    assert {:print, "live"} = Open.owner("jcode", "/work", opts)
  end
end
