defmodule PoliankaWeb.Actions.PagesB do
  @moduledoc """
  Document sheets (parity row 23, TS `/n/{nid}/doc/{doc}` and `/api/nodes/{nid}/docs/{doc}`): read a
  session's document from its workstation with `doc_get`, save it with `edit_doc {text, base_hash}`.
  Both are session commands awaited for an answer (doc fetch: `:doc_fetch_timeout_ms`, default 15 s).
  Errors: `{:error, %{"error" => code, "detail" => text}}`, codes as the TS JSON (offline, timeout, conflict...).
  """
  alias Polianka.Topic
  alias PoliankaWeb.Read

  @docs ~w(task_card plan understanding build_spec fix_diagnosis suggestion)
  @labels %{"task_card" => "task card", "build_spec" => "build spec", "fix_diagnosis" => "fix diagnosis"}
  @max_bytes 256 * 1024

  def docs, do: @docs
  def label(doc), do: Map.get(@labels, doc, doc)

  @doc "Command args for `doc` of `nid`, with `ref`/`path` from the query; `:error` for an unknown doc."
  def doc_args(nid, doc, q \\ %{}) do
    if doc in @docs,
      do:
        {:ok,
         Enum.reduce(~w(ref path), %{"node" => nid, "doc" => doc}, fn k, a ->
           if q[k] in [nil, ""], do: a, else: Map.put(a, k, to_string(q[k]))
         end)},
      else: {:error, %{"error" => "not_found", "detail" => "unknown doc"}}
  end

  @doc "Fetch the document: `{:ok, %{\"text\", \"path\", \"base_hash\", ...}}`."
  def doc_get(nid, doc, q \\ %{}) do
    t = Polianka.Config.get(:doc_fetch_timeout_ms)

    with {:ok, args} <- doc_args(nid, doc, q),
         {:ok, d} <- run(nid, "doc_get", args, t) do
      {:ok, Map.put_new(d, "base_hash", d["hash"])}
    end
  end

  @doc "Save `text` over `base_hash` (`edit_doc`); a changed file answers conflict."
  def doc_put(nid, doc, text, base_hash, q \\ %{}) do
    cond do
      not is_binary(text) or base_hash in [nil, ""] ->
        {:error, %{"error" => "invalid_args", "detail" => "text and base_hash required"}}

      byte_size(text) > @max_bytes ->
        {:error, %{"error" => "too_large", "detail" => "document too large (256 KiB)"}}

      true ->
        with {:ok, args} <- doc_args(nid, doc, q),
             do: run(nid, "edit_doc", Map.merge(args, %{"text" => text, "base_hash" => base_hash}), 10_000)
    end
  end

  # app env `:test_pagesb_cmd` (a 4-arity fun) replaces the topic command round trip in tests
  defp run(nid, op, args, t) do
    case Polianka.Config.get(:test_pagesb_cmd) do
      f when is_function(f, 4) -> f.(nid, op, args, t)
      _ -> run_cmd(nid, op, args, t)
    end
  end

  defp run_cmd(nid, op, args, t) do
    with {:ok, tid} <- wrap(Read.topic_of(nid, 2_000)),
         {:ok, _} <- wrap(Read.ensure_topic(tid, 2_000)),
         {:ok, %{"id" => id}} <-
           wrap(
             safe(fn ->
               Topic.command(
                 tid,
                 %{"op" => op, "args" => args, "node" => nid, "actor" => "human", "via" => "web"},
                 2_000
               )
             end)
           ) do
      case safe(fn -> Polianka.Commands.await(tid, id, t) end) do
        {:ok, %{"status" => s} = c} when s in ["ok", "applied"] ->
          {:ok, unwrap(c["data"] || c["result"])}

        {:ok, %{"status" => s} = c} when s in ["failed", "dead", "expired"] ->
          {:error, %{"error" => c["error"] || "failed", "detail" => c["detail"]}}

        {:ok, _} ->
          {:error, %{"error" => "timeout", "detail" => "no answer from the workstation in #{div(t, 1000)} s"}}

        e ->
          wrap(e)
      end
    end
  end

  defp unwrap(%{"data" => %{} = d}), do: d
  defp unwrap(%{} = r), do: r
  defp unwrap(_), do: %{}

  defp wrap({:error, %{"error" => _}} = e), do: e
  defp wrap({:error, :not_found}), do: {:error, %{"error" => "not_found", "detail" => "unknown session"}}
  defp wrap({:error, :timeout}), do: {:error, %{"error" => "timeout", "detail" => "the store is slow"}}

  defp wrap({:error, {code, detail}}) when is_atom(code),
    do: {:error, %{"error" => to_string(code), "detail" => to_string(detail)}}

  defp wrap({:error, e}) when is_binary(e), do: {:error, %{"error" => e, "detail" => nil}}
  defp wrap({:error, e}), do: {:error, %{"error" => inspect(e), "detail" => nil}}
  defp wrap(ok), do: ok

  defp safe(f) do
    f.()
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    :exit, r -> {:error, {:exit, inspect(r)}}
  end
end
