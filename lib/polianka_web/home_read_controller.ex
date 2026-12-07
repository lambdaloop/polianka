defmodule PoliankaWeb.HomeReadController do
  @moduledoc """
  `GET /home/api/read/:fun?nid=&before=&limit=` (spec c15, lane L2): a home read (`PoliankaWeb.Read.Home`, only
  the functions in `Read.Home.funs/0`) answered from the store of the topic this endpoint is home of, as JSON
  `%{seq, result}`; `seq` is the view seq the answer reflects, so a shadow compare on the hub can tell a real
  difference from a copy that is behind.

  Answered on a topic node (its own store) and on a machine's pages endpoint for a topic it serves now
  (`Polianka.Machine.Pages`: the read runs in the topic's node, over its `cli.sock`; a node that does not run is
  503 `node_down`). The hub, or a session this endpoint does not
  serve, gets 404 `not_home`: it never falls back to the old reader.
  """
  use Phoenix.Controller, formats: [:json]
  import Plug.Conn
  alias Polianka.Machine.Pages, as: MachinePages
  alias Polianka.Pages.Views
  alias PoliankaWeb.Read.{Home, Select}

  def show(conn, %{"fun" => fun, "nid" => nid} = p) when is_binary(nid) and nid != "" do
    with {:ok, f} <- fun(fun),
         {:ok, opts, run} <- where(conn, nid) do
      reply(conn, run.(f, Keyword.merge(opts, read_opts(f, p))))
    else
      {:error, status, msg} -> conn |> put_status(status) |> json(%{error: msg})
    end
  end

  def show(conn, _), do: conn |> put_status(400) |> json(%{error: "nid required"})

  defp reply(conn, {:ok, seq, v}), do: json(conn, %{seq: seq, result: v})
  defp reply(conn, {:error, seq, :not_found}), do: conn |> put_status(404) |> json(%{error: "not_found", seq: seq})
  defp reply(conn, {:error, seq, why}), do: conn |> put_status(503) |> json(%{error: inspect(why), seq: seq})
  defp reply(conn, {:error, :node_down}), do: conn |> put_status(503) |> json(%{error: "node_down"})
  defp reply(conn, {:error, why}), do: conn |> put_status(503) |> json(%{error: inspect(why)})

  defp fun(name) do
    case Enum.find(Home.funs(), &(Atom.to_string(&1) == name)) do
      nil -> {:error, 404, "no home read #{name}"}
      f -> {:ok, f}
    end
  end

  defp answer(f, nid, args) do
    seq = seq(Home.store(args))

    case apply(Home, f, [nid, args]) do
      {:ok, v} -> {:ok, seq, v}
      {:error, why} -> {:error, seq, why}
    end
  end

  # where the read runs: in the node of this endpoint's homed topic of `nid` (machine), here, or not here
  defp where(conn, nid) do
    cond do
      PoliankaWeb.HomeEndpoint.machine?(conn) ->
        case Select.machine(nid) do
          nil -> {:error, 404, "not_home"}
          tid -> {:ok, [], &unwrap(MachinePages.call(tid, {:home, &1, nid, &2}))}
        end

      is_binary(Home.topic()) ->
        {:ok, [topic: Home.topic()], &answer(&1, nid, &2)}

      true ->
        {:error, 404, "not_home"}
    end
  end

  defp unwrap({:ok, res}), do: res
  defp unwrap(err), do: err

  defp read_opts(:transcript, p),
    do: Enum.reject([before: num(p["before"]), limit: int(p["limit"])], &is_nil(elem(&1, 1)))

  defp read_opts(_, _), do: []

  defp seq(store) do
    case Views.seq(store) do
      {:ok, n} -> n
      _ -> nil
    end
  catch
    kind, reason -> Polianka.Safe.fallback(:home_read_controller_seq, kind, reason, nil)
  end

  defp int(v) do
    case Integer.parse(to_string(v || "")) do
      {n, _} when n > 0 -> min(n, 500)
      _ -> nil
    end
  end

  defp num(v) when v in [nil, ""], do: nil

  defp num(v) do
    case Float.parse(to_string(v)) do
      {f, ""} -> if f == trunc(f), do: trunc(f), else: f
      _ -> nil
    end
  end
end
