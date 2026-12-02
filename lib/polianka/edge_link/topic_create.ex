defmodule Polianka.EdgeLink.TopicCreate do
  @moduledoc """
  Core's answer to `_topic_create` (step 7b): an edge-only host node asks core to create a topic whose
  manager runs on that edge (`Polianka.CLI.Open.create/2`).

  The host is always the link's authenticated edge (`Polianka.EdgeLink.Core.tool_req/4`'s `edge`),
  never a value from the frame. Refused unless `:remote_edges` is literally `true` (stricter than
  `PoliankaWeb.EdgeSocket.enabled?/0`, which also admits a core-only node) and that edge is paired and up in
  `Polianka.EdgeLink.Core.edges/1`.

  Opts (tests): `:create` (`(name, kw) -> {:ok, %{topic, manager}} | {:error, term}`, default
  `Polianka.Topic.create/2`), `:edges` (status map instead of asking `:core`), `:core`.
  """

  alias Polianka.Tools

  @doc "Send `{:edge_push, res(edge, frame, opts)}` to `reply_to` (the edge socket)."
  def push(reply_to, edge, frame, opts), do: send(reply_to, {:edge_push, res(edge, frame, opts)})

  @doc "The ToolResFrame for a `_topic_create` (or `_topic_rows`, Locality.rows_res/1) ToolReqFrame from `edge`."
  def res(edge, frame, opts \\ [])
  def res(_edge, %{"tool" => "_topic_rows"} = frame, _opts), do: Polianka.Locality.rows_res(frame)

  def res(edge, %{"req_id" => id} = frame, opts) do
    args = if is_map(frame["args"]), do: frame["args"], else: %{}

    with :ok <- allowed(edge, opts),
         {:ok, name} <- name(args) do
      create = opts[:create] || (&Polianka.Topic.create/2)
      kw = [host: edge, cwd: str(args["cwd"]), slug: str(args["slug"]), explicit: true]

      case create.(name, kw) do
        {:ok, %{topic: t, manager: m}} ->
          Tools.to_res_frame(id, {:ok, %{"text" => "created #{t}", "details" => %{"topic" => t, "manager" => m}}})

        {:error, e} ->
          Tools.to_res_frame(id, {:error, if(is_binary(e), do: e, else: inspect(e))})
      end
    else
      {:error, msg} -> Tools.to_res_frame(id, {:error, msg})
    end
  rescue
    e -> Tools.to_res_frame(frame["req_id"], {:error, "topic create failed: " <> Exception.message(e)})
  catch
    :exit, r -> Tools.to_res_frame(frame["req_id"], {:error, "topic create failed: #{inspect(r, limit: 5)}"})
  end

  defp allowed(edge, opts) do
    cond do
      not remote_edges?() ->
        {:error, "_topic_create refused: this core does not accept remote edges"}

      not is_binary(edge) or edge == "" ->
        {:error, "_topic_create refused: unauthenticated link"}

      not up?(edge, opts) ->
        {:error, "_topic_create refused: edge #{inspect(edge)} is not paired and up"}

      true ->
        :ok
    end
  end

  # literally `remote_edges: true` (POLIANKA_REMOTE_EDGES=1), stricter than EdgeSocket.enabled?/0
  defp remote_edges?, do: Polianka.Config.get(:remote_edges) == true

  defp up?(edge, opts) do
    edges =
      Keyword.get_lazy(opts, :edges, fn -> Polianka.EdgeLink.Core.edges(opts[:core] || Polianka.EdgeLink.Core) end)

    match?(%{up: true}, is_map(edges) && edges[edge])
  catch
    :exit, _ -> false
  end

  defp name(%{"name" => n}) when is_binary(n) and n != "", do: {:ok, n}
  defp name(_), do: {:error, "_topic_create: missing name"}

  defp str(v) when is_binary(v) and v != "", do: v
  defp str(_), do: nil
end
