defmodule Polianka.Tools.Hub.SpecDelegation do
  @moduledoc """
  Build spec cards that the topic manager decides. While the topic's setting specs_to_manager is on
  (the default), the manager reads a spec and approves or rejects it with hub_approve. Lili can still
  decide, and an undo of an approval sends the spec back to her as a new card.
  """

  alias Polianka.Projection.Db
  alias Polianka.Projection.Inbox
  import Polianka.Tools.Hub.Common
  import Polianka.Tools.Hub.EdgeIo

  @spec_review %{"id" => "spec review"}

  @doc "A topic's build specs go to its manager unless its settings turn specs_to_manager off."
  def specs_to_manager?(settings), do: not (is_map(settings) and settings["specs_to_manager"] == false)

  # a build spec card the manager approves or rejects while the topic's setting is on; {:error, nil}
  # for other cards and for a topic that keeps specs with Lili (the routine checks then apply)
  @doc """
  The rerun of an approve after its own spec answer (the tool runner reruns the call once the answer's io is done):
  the card it answered is no longer open, so a call without an explicit ask targets that card, or nil.
  """
  def rerun_target(a) do
    done = io_done(:spec_answer)
    if blank?(a["ask"]) and is_binary(done), do: {:ok, done}
  end

  # a second approve of a card the manager already answered with the same option (delegated): the topic re-sends the
  # notice when it never reached the session, instead of this refusing the approve
  defp redelivery?(ask, opt) do
    is_map(ask["answer"]) and ask["answer"]["via"] == "delegation" and
      to_string(ask["answer"]["option"]) == to_string(opt)
  end

  def check(%{"irreversible_class" => "build_spec"} = ask, opt, ctx) do
    settings = (Db.get(ctx.proj, "topics", ctx.topic) || %{})["settings"]

    cond do
      not specs_to_manager?(settings) ->
        {:error, nil}

      # the rerun after this approve's own answer sees the card answered: that is the answer, not a refusal
      ask["status"] != "open" and io_done(:spec_answer) != ask["id"] and not redelivery?(ask, opt) ->
        {:error, "the spec card is #{ask["status"]}"}

      truthy?(ask["reopened"]) and opt != "reject" ->
        {:error, "this spec was undone: the manager may only reject it, not approve it"}

      opt not in ~w(approve reject) ->
        {:error, "a build spec takes approve or reject"}

      true ->
        chk = %{
          kind: "build_spec",
          bounds: "spec approval",
          class: "build_spec",
          session: ask["session"] || ask["node"]
        }

        {:ok, chk, @spec_review}
    end
  end

  def check(%{"gate" => %{"fast" => true}} = ask, opt, ctx), do: check_fast(ask, opt, ctx)

  def check(_ask, _opt, _ctx), do: {:error, nil}

  # the "small fix started" review card (label fix) is a spec decision too: approve it (fine as a small fix) or
  # reject it (needs a full spec). Not a build_spec to undo: approving it changes nothing, so it has no undo.
  defp check_fast(ask, opt, ctx) do
    settings = (Db.get(ctx.proj, "topics", ctx.topic) || %{})["settings"]

    cond do
      not Inbox.fast_spec?(ask) ->
        {:error, nil}

      not specs_to_manager?(settings) ->
        {:error, nil}

      ask["status"] != "open" and io_done(:spec_answer) != ask["id"] and not redelivery?(ask, opt) ->
        {:error, "the small-fix card is #{ask["status"]}"}

      opt not in ~w(approve reject) ->
        {:error, "a small-fix card takes approve (fine as a small fix) or reject (needs a full spec)"}

      true ->
        chk = %{
          kind: "small_fix",
          bounds: "small fix review",
          class: "build_spec",
          session: ask["session"] || ask["node"]
        }

        {:ok, chk, @spec_review}
    end
  end

  # a build spec answer runs the spec gate, which only the topic's command path runs (the edge does not):
  # the manager answers as Lili would, with actor manager via delegation
  def answer(ctx, r) do
    c = %{
      "op" => "answer_ask",
      "node" => r.asker,
      "actor" => "manager",
      "via" => "delegation",
      "args" => %{"ask" => r.id, "option" => r.option}
    }

    case io(
           {:spec_answer, r.id},
           {:error, "the spec answer did not run"},
           fn -> Polianka.Topic.command(ctx.topic, c, 15_000) end,
           15_000
         ) do
      {:ok, _} -> {:ok, :topic}
      # a second approve re-sent the notice (topic side): the session gets it, so this is not a refusal
      {:error, {:notice_resent, _}} -> {:ok, :topic}
      {:error, e} -> {:error, "the spec answer was refused: #{inspect(e)}"}
      other -> {:error, "the spec answer did not run: #{inspect(other)}"}
    end
  end

  # an approved spec goes back to Lili as a new card (hub-side spec_reopen, see native_answer)
  def undo(%{kind: "build_spec"}, ask) do
    case (ask["gate"] || %{})["spec_path"] do
      path when path in [nil, false, ""] ->
        nil

      path ->
        %{
          "op" => "spec_reopen",
          "args" => %{"node" => ask["session"] || ask["node"], "ask" => ask["id"], "spec_path" => path},
          "label" => "Undo: send the spec back to Lili"
        }
    end
  end

  def undo(_chk, _ask), do: nil

  @doc """
  Tells the builder session to hold after an undo sent its approved spec back to Lili
  (off-process). Returns :ok.
  """
  def hold_builder(proj, topic, session, ask_id, rel, now) do
    host = Db.get(proj, "topics", topic)["host"]

    ctx = %{
      proj: proj,
      topic: topic,
      ts: now,
      key: "hold" <> String.replace(to_string(ask_id), ~r/[^A-Za-z0-9]/, ""),
      session: nil,
      edge: if(is_binary(host) and host != "", do: host)
    }

    if is_binary(session) do
      deliver(
        ctx,
        session,
        "follow_up",
        "Lili sent the spec #{rel} back for a new decision. Hold: change no files until she approves it again."
      )
    end

    :ok
  end
end
