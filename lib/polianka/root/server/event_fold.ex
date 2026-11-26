defmodule Polianka.Root.Server.EventFold do
  @moduledoc false

  alias Polianka.Root.Obligations
  alias Polianka.Root.Server.{Outbox}

  @doc "pure: fold committed events into the obligations store"
  def obl_from_events(obl, root, evs, now), do: Enum.reduce(evs, obl, &obl_event(&1, &2, root, now))

  def obl_event(
        %Polianka.Boundary.Event{
          payload: %Polianka.Boundary.Events.InputReceived{from: from} = p,
          type: "input.received"
        },
        obl,
        root,
        now
      )
      when is_binary(from) do
    cond do
      p.node == root and from != root and p.reason in [nil, "message", "blocked"] ->
        Obligations.note_message(obl, from, to_string(p.text || ""), now)

      from == root and is_binary(p.node) and p.node != root ->
        obl |> Obligations.answered(p.node) |> Obligations.unwait(p.node, root) |> Obligations.unwait(p.node, "manager")

      true ->
        obl
    end
  end

  def obl_event(
        %Polianka.Boundary.Event{payload: %Polianka.Boundary.Events.SessionStatus{waiting_on: w} = p, extra: x},
        obl,
        _root,
        now
      )
      when is_list(w) do
    sid = p.node || x["node"]
    if is_binary(sid), do: Obligations.declare_waiting(obl, sid, waiting_ids(w), now), else: obl
  end

  def obl_event(%Polianka.Boundary.Event{type: t, payload: p, extra: x}, obl, _root, _now)
      when t in ["session.stopped", "session.completed", "session.archived"] do
    sid = (is_map(p) && p["node"]) || x["node"]
    if is_binary(sid), do: Obligations.forget(obl, sid), else: obl
  end

  def obl_event(_, obl, _root, _now), do: obl

  defp waiting_ids(w) do
    Enum.flat_map(w, fn
      t when is_binary(t) -> [t]
      %{"id" => t} when is_binary(t) -> [t]
      %{"session" => t} when is_binary(t) -> [t]
      _ -> []
    end)
  end

  @doc false
  # R8: committed ledger.appended events become ledger lines (fed to the manager prompt card)
  def ledger_from_events(lines, evs) do
    new =
      Enum.flat_map(evs, fn ev ->
        case {ev.type, ev.payload} do
          {"ledger.appended", %{"kind" => "entry", "entry" => %{"id" => _} = e}} -> [Map.put(e, "kind", "entry")]
          {"ledger.appended", %{"kind" => "status", "status" => %{"target" => _} = s}} -> [Map.put(s, "kind", "status")]
          _ -> []
        end
      end)

    if new == [],
      do: lines,
      else: lines |> Polianka.Root.Ledger.merge_lines(new) |> Polianka.Root.Ledger.refold_lines(500)
  end

  # R22 (root.ts notifyOverride): Lili superseded an assumption -> tell the session that made it
  def notify_overrides(st, old, evs) do
    Enum.reduce(evs, st, fn
      %Polianka.Boundary.Event{
        type: "ledger.appended",
        payload: %{"kind" => "entry", "entry" => %{"supersedes" => lid} = e}
      },
      st
      when is_binary(lid) ->
        case Enum.find(old, &(&1["id"] == lid and &1["type"] == "assumption")) do
          nil ->
            st

          # a steer: the change reaches the session at its next step, not after its turn (Lili 11-23)
          a ->
            Outbox.deliver_async(
              st,
              {:answer, "override #{lid}"},
              override_owner(a, st.root_sid),
              override_text(a, e),
              "steer"
            )
        end

      _, st ->
        st
    end)
  end

  def override_owner(a, root) do
    get_in(a, ["by", "node"]) || get_in(a, ["source", "node"]) ||
      Enum.find_value(List.wrap(a["links"]), &(&1["kind"] == "session" && &1["ref"])) || root
  end

  @doc false
  def override_text(a, e) do
    note = get_in(e, ["fields", "note"])
    mw = get_in(a, ["fields", "meanwhile"])
    txt = a["text"] || ""
    txt = if String.length(txt) > 120, do: String.slice(txt, 0, 119) <> "…", else: txt

    Enum.join(
      [
        ~s|[polianka override] Lili overrode your assumption #{a["id"]} ("#{txt}").|,
        "Decision now (#{e["id"]}): #{e["text"]}.#{if note, do: ~s| Her note: "#{note}"|, else: ""}",
        "#{if mw, do: ~s|You noted meanwhile: "#{mw}". |, else: ""}Stop or redo work that depended on it, then say what you changed. Don't argue or re-ask unless you have new evidence."
      ],
      "\n"
    )
  end
end
