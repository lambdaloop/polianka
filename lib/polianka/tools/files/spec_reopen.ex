defmodule Polianka.Tools.Files.SpecReopen do
  @moduledoc """
  Undo of a spec approval (approval.delegated undo): the approved spec goes back to Lili as a new
  open build_spec card. That card is marked reopened, so the topic manager cannot answer it, and the
  gate waits in submitted state until she decides.
  """

  alias Polianka.Tools.Files.Store

  @doc """
  Sends the spec `rel` back to Lili when `ask_id` is the card that approved its current version.
  Returns `{:ok, new_ask_id}` or `{:error, message}`.
  """
  def reopen(ctx, rel, ask_id) do
    g = Store.get(ctx, rel)
    spec = (g && g["spec"]) || %{}

    if g != nil and g["state"] == "approved" and spec["ask"] == ask_id and is_binary(spec["sha"]) do
      do_reopen(ctx, g, rel, spec)
    else
      {:error, "the spec #{rel} is not the version approved by that card; nothing to undo"}
    end
  end

  defp do_reopen(ctx, g, rel, spec) do
    sha = spec["sha"]
    title = g["title"] || rel
    new_id = Store.create_ask(ctx, undo_card(ctx, draft(rel, title, sha)))

    g =
      Map.merge(g, %{
        "state" => "submitted",
        "submitted" => %{
          "sha" => sha,
          "ask" => new_id,
          "at" => Store.now(ctx),
          "revise" => false,
          "snap" => spec["snap"]
        }
      })

    Store.put(ctx, g)

    Store.emit_gate(
      ctx,
      "spec_reopened",
      g,
      g["owner"],
      %{"by" => "human", "spec_sha" => sha, "ask" => new_id},
      "build spec sent back to Lili: #{title}"
    )

    {:ok, new_id}
  end

  # the undo goes to the topic manager, which may only reject it; with the topic's specs kept with Lili
  # (specs_to_manager off, set by the native answer path) Lili gets the approve card as before
  defp undo_card(ctx, draft) do
    if Map.get(ctx, :specs_to_manager, true),
      do:
        Polianka.Tools.ManagerCards.decline_only(
          draft,
          "this spec was approved and then undone: only Lili may approve it again"
        ),
      else: draft
  end

  defp draft(rel, title, sha) do
    %{
      "kind" => "review",
      "takeaway" => String.slice("Approve build spec again: #{title}", 0, 120),
      "body" =>
        "Sent back to you after an approval (undo). The spec #{rel} (sha #{String.slice(sha, 0, 12)}) " <>
          "waits until you decide. Approve it to let the builder go on, or reject it to send it back to drafting.",
      "options" => [
        %{
          "id" => "approve",
          "label" => "Approve",
          "consequence" => "the builder goes on; only the listed files may change"
        },
        %{"id" => "reject", "label" => "Reject", "consequence" => "back to drafting; your reason goes to the builder"}
      ],
      "recommended" => "approve",
      "allow_free_text" => true,
      "blocking" => true,
      "auto_assume" => false,
      "irreversible_class" => "build_spec",
      "reopened" => true,
      "gate" => %{"module" => "spec", "spec_path" => rel, "spec_sha" => sha, "revise" => false},
      "meanwhile" => "the builder holds; the checkout is not changed"
    }
  end
end
