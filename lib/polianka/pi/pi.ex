defmodule Polianka.Pi do
  @moduledoc """
  pi topics on the edge (spec §5.2). `start_topic/1` starts (or finds) the
  `Pi.Conn` of a topic's pi session under `Polianka.Sessions`, the same
  DynamicSupervisor as jcode sessions, so a pi session is a session like any
  other. With `:launch` the edge runs the Node host itself; without it an
  interactive pi (the extension in `pi-adapter/extension.mjs`) connects.
  """
  alias Polianka.Pi.Conn

  @doc "Start or find a topic's pi session. Opts as `Polianka.Pi.Conn` plus `:sup` (default Polianka.Sessions)."
  def start_topic(opts) do
    id = Keyword.get_lazy(opts, :id, fn -> "pi_" <> to_string(opts[:topic]) end)
    opts = Keyword.put(opts, :id, id)
    # hub_* tools: a ctx over the edge link unless the caller gave one (or a :tool_fun)
    opts =
      if opts[:tool_fun],
        do: opts,
        else: Keyword.put_new_lazy(opts, :tool_ctx, fn ->
          Polianka.Tools.Ctx.build(id, opts[:topic] || id, opts[:cwd], opts[:role], budget_ms: 2_500)
        end)

    case Conn.whereis(id) do
      nil ->
        case DynamicSupervisor.start_child(Keyword.get(opts, :sup, Polianka.Sessions), {Conn, opts}) do
          {:ok, _} -> {:ok, id}
          {:error, {:already_started, _}} -> {:ok, id}
          e -> e
        end

      _ ->
        {:ok, id}
    end
  end

  defdelegate route_hello(hello, local), to: Conn
end
