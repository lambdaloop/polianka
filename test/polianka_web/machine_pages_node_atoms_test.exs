defmodule PoliankaWeb.MachinePagesNodeAtomsTest do
  @moduledoc """
  A dev-mode (interactive) topic node decodes the `page` verb `:safe`, which refuses atoms not yet in the atom
  table. The first page send carries `idem_key:` before `Polianka.Pages.Send` is loaded: the node must still
  decode it (STATE §7.8 a). Run in a fresh peer BEAM so no module is preloaded.
  """
  use ExUnit.Case, async: true

  test "a fresh interactive node decodes a page send before Send is loaded" do
    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, args: [~c"-mode", ~c"interactive"]})
    on_exit(fn -> catch_exit(:peer.stop(peer)) end)

    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])
    # the atom must be fresh in the peer: nothing that names it is loaded yet
    assert :peer.call(peer, :code, :is_loaded, [Polianka.Pages.Send]) == false
    {:ok, _} = :peer.call(peer, Application, :ensure_all_started, [:telemetry])

    call = Base.encode64(:erlang.term_to_binary({:send_on, "n", [idem_key: "k"]}))
    reply = :peer.call(peer, Polianka.Machine.Pages.Node, :verb, [call, "t-atoms"])
    refute (reply["error"] || "") =~ "unsafe external representation"
    # no topic node runs in the bare peer: the send is refused downstream, after the decode
    assert %{"ok" => true} = reply
  end
end
