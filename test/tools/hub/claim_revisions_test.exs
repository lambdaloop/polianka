defmodule Polianka.Tools.Hub.ClaimRevisionsTest do
  # A claim revised through hub_claim (the agent-facing name) with the real argument shape:
  # text, a media file, revises, change and reason. The edge (Polianka.Tools.call) turns each
  # call into a tool_req frame for core; the frame goes to core exactly as the outbox gets it.
  # Each revision must reach core as a result that supersedes the claim's newest version, and
  # core's reply must be ok (a core refusal is otherwise silent: the agent only sees "queued").
  use ExUnit.Case, async: false
  alias Polianka.Projection.Db
  alias Polianka.Test.ToolHost
  alias Polianka.Tools

  @moduletag :tmp_dir
  @topic "tp_claimrev"
  @root "s_root"

  defp start(dir) do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, settings: %{}, name: "claimrev")
    {ToolHost.store(), @topic}
  end

  # the edge call (what the agent's tool call does), then core handles the frame it queued
  defp edge(dir, tool, args) do
    me = self()

    ctx = %{
      session_id: @root,
      topic: @topic,
      cwd: dir,
      outbox: fn frame ->
        send(me, {:outbox, frame})
        :ok
      end
    }

    assert {:ok, %{"text" => text}} = Tools.call(ctx, tool, args)
    assert_received {:outbox, frame}
    {text, ToolHost.handle(Map.put(frame, "topic", @topic))}
  end

  defp results_created do
    ToolHost.events(@topic)
    |> Enum.filter(&(&1["type"] == "result.created"))
    |> Enum.map(& &1["payload"]["result"])
  end

  test "five hub_claim revisions of one claim each supersede the newest version", %{tmp_dir: dir} do
    {_store, h} = start(dir)
    png = Path.join(dir, "fig.png")
    File.write!(png, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>)

    claim = fn text, extra ->
      Map.merge(
        %{"text" => text, "media" => [%{"path" => png, "caption" => "accuracy by seed"}], "label" => "observed"},
        extra
      )
    end

    {text0, rep0} = edge(dir, "hub_claim", claim.("acc 0.90 on A", %{}))
    assert text0 =~ "queued", text0
    assert %{"ok" => true} = rep0, inspect(rep0)
    [r1] = results_created()
    cid = r1["id"]
    assert r1["claim_id"] == cid

    texts = ["acc 0.91 on A", "acc 0.92 on A", "acc 0.93 on A", "acc 0.94 on A", "acc 0.95 on A"]

    for {text, i} <- Enum.with_index(texts, 2) do
      {_, rep} =
        edge(
          dir,
          "hub_claim",
          claim.(text, %{"revises" => cid, "change" => "revised", "reason" => "revision #{i}"})
        )

      assert %{"ok" => true} = rep, "revision #{i}: #{inspect(rep)}"
    end

    created = results_created()
    assert length(created) == 6, "expected 6 result.created, got #{length(created)}"
    [_ | revs] = created

    for {r, prev} <- Enum.zip(revs, [r1 | Enum.drop(revs, -1)]) do
      assert r["claim_id"] == cid
      assert r["version_kind"] == "revised"
      assert r["supersedes"] == prev["id"]
      assert r["reason"] =~ "revision"
    end

    p = ToolHost.projection(h)
    last = List.last(created)
    assert Db.get(p, "results", cid)["superseded_by"] != nil
    assert Db.get(p, "results", last["id"])["superseded_by"] in [nil, ""]
    assert Db.get(p, "results", last["id"])["claim"] == "acc 0.95 on A"

    listing = ToolHost.call(h, 20, "hub_results", %{}, @root)
    assert %{"ok" => true} = listing
    assert listing["text"] =~ "acc 0.95 on A", listing["text"]
    # hub_results lists the newest version only; the superseded versions need an explicit status
    assert length(String.split(listing["text"], "\n")) == 1, listing["text"]
    refute listing["text"] =~ "acc 0.90 on A"
    # replies are cached by req id, so each call needs its own call number
    old = ToolHost.call(h, 21, "hub_results", %{"status" => "superseded"}, @root)
    assert old["text"] =~ "acc 0.94 on A", old["text"]

    # the session feed shows the newest version as one item, marked as revising the one before, with its reason
    rows = Db.where(p, "results", &(&1["topic"] == @topic))
    # this test has no upload client: the blob an upload would set is given to the stored figures
    atts =
      p
      |> Db.where("attachments", fn _ -> true end)
      |> Enum.map(&Map.put(&1, "blob", "sha256:" <> String.duplicate("b", 64)))

    last_post = Db.get(p, "results", last["id"])["post"]
    assert [%{"kind" => "image", "caption" => "accuracy by seed"}] = Enum.filter(atts, &(&1["post"] == last_post))
    assert [item] = PoliankaWeb.ReportLive.Model.chat_items([], rows, atts, all: true)
    assert item.id == last["id"]
    assert item.takeaway == "acc 0.95 on A"
    assert item.revision.label == "Revises"
    assert item.revision.claim == "acc 0.94 on A"
    assert item.revision.reason == "revision 6"
    assert item.figures != []
    assert item.cl.v == 6
  end

  test "a text-only revision of a claim stays on its chain and is listed as the newest version", %{tmp_dir: dir} do
    {_store, h} = start(dir)
    png = Path.join(dir, "fig.png")
    File.write!(png, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>)

    {_, _} =
      edge(dir, "hub_claim", %{
        "text" => "gap 0.10",
        "media" => [%{"path" => png, "caption" => "gap"}],
        "label" => "observed"
      })

    [r1] = results_created()

    {_, rep} =
      edge(dir, "hub_claim", %{
        "text" => "gap 0.11",
        "revises" => r1["id"],
        "change" => "revised",
        "reason" => "text only"
      })

    assert %{"ok" => true} = rep, inspect(rep)
    assert [_, r2] = results_created()
    assert r2["claim"] == "gap 0.11"
    assert r2["claim_id"] == r1["id"]
    assert r2["supersedes"] == r1["id"]
    assert r2["reason"] == "text only"

    listing = ToolHost.call(h, 20, "hub_results", %{}, @root)
    assert listing["text"] =~ "gap 0.11"
    refute listing["text"] =~ "gap 0.10"
  end

  # The reply to a queued call names the request ULID in upper case ("queued as 01M8..."), and agents
  # copy that id into revises. The stored result id is "r_" plus the same ULID in lower case. Core must
  # map the queued form to the stored claim, or the revision is refused after the agent was told "queued".
  defp queued_id(text) do
    [_, id] = Regex.run(~r/queued as (\S+)/, text)
    id
  end

  for {label, form} <- [{"queued (upper-case ULID)", :upper}, {"stored r_ id", :stored}, {"mixed case", :mixed}] do
    @form form
    test "a revision naming the claim by its #{label} reaches the claim", %{tmp_dir: dir} do
      {_store, _h} = start(dir)
      png = Path.join(dir, "fig.png")
      File.write!(png, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>)

      {text0, rep0} =
        edge(dir, "hub_claim", %{
          "text" => "gap 0.10",
          "media" => [%{"path" => png, "caption" => "gap"}],
          "label" => "observed"
        })

      assert %{"ok" => true} = rep0, inspect(rep0)
      [r1] = results_created()
      queued = queued_id(text0)
      assert r1["id"] == "r_" <> String.downcase(queued)

      given =
        case @form do
          :upper -> queued
          :stored -> r1["id"]
          :mixed -> String.slice(queued, 0, 5) <> String.downcase(String.slice(queued, 5, 21))
        end

      {_, rep} =
        edge(dir, "hub_claim", %{
          "text" => "gap 0.11",
          "revises" => given,
          "change" => "revised",
          "reason" => "text only"
        })

      assert %{"ok" => true} = rep, inspect(rep)
      assert [_, r2] = results_created()
      assert r2["claim"] == "gap 0.11"
      assert r2["claim_id"] == r1["id"]
      assert r2["supersedes"] == r1["id"]
      assert r2["version_kind"] == "revised"
    end
  end

  test "a revision naming no known claim is refused by core", %{tmp_dir: dir} do
    {_store, _h} = start(dir)
    png = Path.join(dir, "fig.png")
    File.write!(png, <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 0>>)

    {_, _} =
      edge(dir, "hub_claim", %{
        "text" => "gap 0.10",
        "media" => [%{"path" => png, "caption" => "gap"}],
        "label" => "observed"
      })

    {_, rep} =
      edge(dir, "hub_claim", %{
        "text" => "gap 0.11",
        "revises" => "01M8ZZZZZZZZZZZZZZZZZZZZZZ",
        "change" => "revised",
        "reason" => "no such claim"
      })

    assert %{"ok" => false} = rep, inspect(rep)
    assert rep["text"] =~ "unknown claim", inspect(rep)
    assert length(results_created()) == 1
  end
end
