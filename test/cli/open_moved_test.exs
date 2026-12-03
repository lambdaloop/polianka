defmodule Polianka.CLI.OpenMovedTest do
  # architecture B5 (W11): a topic that lives on a node has no manager on the live node, so an old pjcode would
  # create a second topic of that name. The live node answers "moved" instead.
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open

  defmodule Api do
    def put(k, v), do: :persistent_term.put({__MODULE__, k}, v)
    def get(k, d \\ nil), do: :persistent_term.get({__MODULE__, k}, d)
    def sessions, do: []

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
  end

  @row %{"topic" => "t_moved", "home" => "m1", "slug" => "proj", "cwd" => "/work"}

  setup do
    for k <- [:handled, :created, :moved], do: :persistent_term.erase({Api, k})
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

  test "a slug no node owns is created as before", %{opts: opts} do
    assert {:print, "none"} = Open.owner("proj", "/work", opts)
    assert {:error, "polianka: creating topic proj: create refused in test"} = Open.run("proj", "/work", %{}, opts)
    assert {"proj", _} = Api.get(:created)
  end
end
