defmodule Polianka.Access.Apply do
  @moduledoc """
  The one way a session's declared access changes (card answer, web `set_access`, `auto_add`,
  project-root routine add all end here through `Polianka.Edge.Runtime`).

  `change(session, new_declared, opts)` is pure: it gives the session fields to store, the
  `session.access_changed` payload to publish and what to do next. The edge applies the result.
  A live session is relaunched when idle (`{:relaunch_when_idle, sid}`) because a sandbox cannot
  change under a running process; a stopped one just starts with it (`:next_start`).

  Opts: `:live` (bool, default status in running/starting/idle), `:widened`, `:actor`, `:via`,
  `:added_before` (entries already waiting for the restart).
  """
  alias Polianka.Access.Policy

  @live ~w(running starting idle)

  @type action :: {:relaunch_when_idle, String.t()} | :next_start

  @spec change(map, map, keyword) :: %{fields: map, event: map, action: action, widened: boolean, added: [String.t()]}
  def change(%{"id" => sid} = s, new, opts \\ []) when is_map(new) do
    live = Keyword.get_lazy(opts, :live, fn -> s["status"] in @live end)
    widened = Keyword.get_lazy(opts, :widened, fn -> widens?(s["access"], new) end)
    added = Enum.uniq(Keyword.get(opts, :added_before, []) ++ added(s["access"], new))
    applies = if live, do: "next_turn", else: "next_start"

    event =
      Map.reject(
        %{
          "node" => sid,
          "from" => s["access"],
          "access" => new,
          "widened" => widened,
          "actor" => opts[:actor],
          "via" => opts[:via],
          "applies" => applies
        },
        fn {_, v} -> is_nil(v) end
      )

    %{
      fields: %{"access" => new, "access_pending_restart" => live, "access_added" => if(live, do: added, else: [])},
      event: event,
      action: if(live, do: {:relaunch_when_idle, sid}, else: :next_start),
      widened: widened,
      added: added
    }
  end

  @doc "Does `new` allow more than `old` (more write entries, commit, jobs or a wider network)?"
  def widens?(old, new) do
    old = old || %{}
    w = fn a, k -> List.wrap(a[k]) end

    w.(new, "write") -- w.(old, "write") != [] or w.(new, "data_write") -- w.(old, "data_write") != [] or
      (new["commit"] == true and old["commit"] != true) or (new["jobs"] == true and old["jobs"] != true) or
      Policy.wider?(new["network"], old["network"])
  end

  @doc "What a change adds: new write entries, `(data)` entries, commit, network."
  def added(from, to) do
    w = fn a, k ->
      case (a || %{})[k] do
        l when is_list(l) -> l
        x when is_binary(x) -> [x]
        _ -> []
      end
    end

    for(k <- ["write", "data_write"], e <- w.(to, k) -- w.(from, k), do: if(k == "write", do: e, else: "#{e} (data)")) ++
      flag_added(from, to)
  end

  defp flag_added(from, to) do
    from = from || %{}
    to = to || %{}
    commit = if to["commit"] == true and from["commit"] != true, do: ["commit"], else: []
    net = if to["network"] in [true, "on"] and from["network"] in [false, "off"], do: ["network"], else: []
    commit ++ net
  end
end
