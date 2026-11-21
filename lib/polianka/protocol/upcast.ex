defmodule Polianka.Protocol.Upcast do
  @moduledoc """
  Upcasters for event payloads written by the TS stack (event version 1) that
  drift from the shared schemas (spec §6.3: versioned events + upcasters).
  Applied on import and on every read of a v1 event; v2 payloads (written by
  Elixir) already validate and pass through unchanged.

  Each clause is backed by rows found in the hub.db copy by
  `test/codegen_roundtrip_test.exs`. The original value is kept under an
  `orig_*` key where the schema allows extra properties.
  """

  @current 2
  def current_version, do: @current

  @link_kinds ~w(result post file url ledger watch ask session commit)
  @attachment_kinds ~w(image video table plot diff html markdown file link)
  @dialog_methods ~w(select confirm input editor)
  @actors ~w(human agent hub auto)
  @vias ~w(tui web cli pty socket delegation)

  @doc """
  Bring `payload` from version `v` to the current version by applying every step
  v -> v+1 in turn. A version above the current one (written by a newer build) is
  returned unchanged; `nil`/0 (unversioned TS rows) count as version 1. Adding a
  version means adding one `step/3` clause for the old current version;
  test/event_store/upcast_test.exs runs every version 0..current through the chain,
  so a missing step fails there, not at runtime.
  """
  @spec upcast(String.t(), map, non_neg_integer | nil) :: map
  def upcast(type, payload, version \\ 1)
  def upcast(_type, payload, _v) when not is_map(payload), do: payload
  def upcast(type, payload, v) when v in [nil, 0], do: upcast(type, payload, 1)
  def upcast(_type, payload, v) when is_integer(v) and v >= @current, do: payload
  def upcast(type, payload, v) when is_integer(v), do: upcast(type, step(v, type, payload), v + 1)

  # one clause per version below @current: v -> v + 1
  defp step(1, type, payload), do: v1(type, payload)

  # turn.ended: ext wrote tools_used as a {} map; the schema wants a list of names.
  defp v1("turn.ended", %{"tools_used" => m} = p) when is_map(m), do: %{p | "tools_used" => Map.keys(m) |> Enum.sort()}

  # session.paused/resumed: actor/via null (root exit) or via "auto" (recovery).
  defp v1(t, p) when t in ["session.paused", "session.resumed"] do
    p
    |> then(fn p -> if Map.get(p, "actor") in @actors or not Map.has_key?(p, "actor"), do: p, else: Map.put(p, "actor", "auto") end)
    |> then(fn p -> if Map.get(p, "via") in @vias or not Map.has_key?(p, "via"), do: p, else: Map.delete(p, "via") end)
  end

  # ledger.appended: spec-approval entries link their spec with kind "ref" (a path).
  defp v1("ledger.appended", %{"entry" => %{"links" => links} = e} = p) when is_list(links) do
    links =
      Enum.map(links, fn
        %{"kind" => k} = l when k in @link_kinds -> l
        %{"kind" => k} = l -> Map.merge(l, %{"kind" => "file", "orig_kind" => k})
        l -> l
      end)

    %{p | "entry" => %{e | "links" => links}}
  end

  # result.created: attachments of kind "text".
  defp v1("result.created", %{"post" => %{"attachments" => as} = post} = p) when is_list(as) do
    as =
      Enum.map(as, fn
        %{"kind" => k} = a when k in @attachment_kinds -> a
        %{"kind" => k} = a -> Map.merge(a, %{"kind" => "file", "orig_kind" => k})
        a -> a
      end)

    %{p | "post" => %{post | "attachments" => as}}
  end

  # ui.dialog_opened: pi's custom dialogs (method "custom") render as input.
  defp v1("ui.dialog_opened", %{"method" => m} = p) when m not in @dialog_methods,
    do: Map.merge(p, %{"method" => "input", "orig_method" => m})

  # guard.decision: "observed" decisions for non-tool checks have tool null.
  defp v1("guard.decision", %{"tool" => t} = p) when not is_binary(t), do: %{p | "tool" => ""}

  defp v1(_type, p), do: p
end
