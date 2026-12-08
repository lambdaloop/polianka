defmodule Polianka.PagesNoLinkTest do
  @moduledoc """
  Lane L (spec c15): the home's page reads call no process. Checked on the compiled code: the modules that
  serve a page on a home import no call into the topic server, the old reader's process paths, the hub or
  the link. (Their store reads go through `Polianka.EventStore.pool_read/4`, the store's read pool.)
  """
  use ExUnit.Case, async: true

  @modules [
    PoliankaWeb.Read.Home,
    PoliankaWeb.Read.HomeTopic,
    Polianka.Pages.Views,
    Polianka.Pages.PageCursor,
    Polianka.Pages.Send
  ]

  @forbidden [
    {GenServer, :call},
    {GenServer, :multi_call},
    {Polianka.Topic, :call},
    {Polianka.Topic, :rows},
    {Polianka.Topic, :row},
    {Polianka.Topic, :command},
    {Polianka.Topic, :ensure_started},
    {Polianka.EventStore, :call},
    {PoliankaWeb.Read, :q},
    {PoliankaWeb.Read, :row},
    {PoliankaWeb.Read, :rows},
    {PoliankaWeb.Read, :safe_call},
    {PoliankaWeb.Read, :ensure_topic},
    {PoliankaWeb.Read, :node},
    {PoliankaWeb.Read, :transcript},
    {PoliankaWeb.Read.Nodes, :node},
    {PoliankaWeb.Read.Nodes, :transcript},
    {PoliankaWeb.Read.Nodes, :outside_pairs},
    {PoliankaWeb.Read.Nodes, :open_asks},
    {PoliankaWeb.Read.Topics, :topic_of},
    {PoliankaWeb.Read.Topics, :ensure_topic},
    {PoliankaWeb.Read.Topics, :topic_table},
    {Polianka.TopicNode.Link, :call}
  ]

  defp imports(mod) do
    {^mod, beam, _} = :code.get_object_code(mod)
    {:ok, {^mod, [imports: imps]}} = :beam_lib.chunks(beam, [:imports])
    for {m, f, _a} <- imps, do: {m, f}
  end

  test "home page modules import no process call" do
    for mod <- @modules do
      bad = Enum.filter(imports(mod), &(&1 in @forbidden))
      assert bad == [], "#{inspect(mod)} calls #{inspect(bad)}"
    end
  end

  test "the check sees calls (the old reader does make them)" do
    assert {PoliankaWeb.Read, :row} in imports(PoliankaWeb.Read.Nodes)
  end
end
