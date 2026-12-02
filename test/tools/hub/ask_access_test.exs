defmodule Polianka.Tools.Hub.AskAccessTest do
  @moduledoc """
  An answer to a question card grants nothing, so hub_ask refuses a question that asks for sandbox access and
  points at hub_access_request. The two cards that did this (segmentation-scorer, 12-02 19:08Z) are the fixtures.
  """
  use ExUnit.Case, async: false
  alias Polianka.Projection
  alias Polianka.Test.ToolHost
  alias Polianka.Tools.Hub.Asks

  @moduletag :tmp_dir
  @topic "tp_ask_access"
  @root "s_root"

  setup %{tmp_dir: dir} do
    ToolHost.boot(dir)
    ToolHost.topic(@topic, @root, name: "t", folder: "/w")
    :ok
  end

  # the card of the first session: a body that names the read problem and an option menu with a grant
  @blocked_body "**Blocked on read access.** The repo folder shows up empty to me, with no read overlay."

  test "a single-question card with a grant option is refused with the pointer" do
    a = %{
      "takeaway" => "Mount the repo read-only?",
      "body" => "The repo root lists as an empty directory in my sandbox.",
      "options" => [
        %{"id" => "A", "label" => "Mount the repo read-only into my sandbox"},
        %{"id" => "C", "label" => "Stop"}
      ],
      "recommended" => "A"
    }

    assert [msg] = Asks.access_ask_errors(a, nil)
    assert msg =~ "hub_access_request"
  end

  test "the questions form with grant_ro is refused" do
    a = %{
      "takeaway" => "Repo read access?",
      "body" => @blocked_body,
      "questions" => [
        %{
          "id" => "repo_read",
          "question" => "How do I get the repo?",
          "options" => [
            %{"id" => "grant_ro", "label" => "Grant read-only on the repo (recommended)"},
            %{"id" => "copy_files", "label" => "Manager copies the files"}
          ]
        }
      ]
    }

    assert [_] = Asks.access_ask_errors(a, nil)
  end

  test "wording alone is enough: give me write access, request network access" do
    for text <- ["Please grant write access to src/", "I need network access to download the venv"] do
      assert [_] = Asks.access_ask_errors(%{"takeaway" => "Access?", "body" => text}, nil), text
    end
  end

  test "an ordinary decision, and a gated irreversible ask, are not refused" do
    assert [] =
             Asks.access_ask_errors(
               %{"takeaway" => "Drop pair-r24m labels?", "body" => "Training only", "options" => ["yes", "no"]},
               nil
             )

    assert [] =
             Asks.access_ask_errors(
               %{"takeaway" => "Ship it?", "body" => "read the diff first", "options" => ["yes"]},
               nil
             )

    # upload / publish / delete cards describe the access they gate: they are their own channel
    a = %{"takeaway" => "Upload it?", "body" => "grant write access to the bucket", "irreversible_class" => "upload"}
    assert [] = Asks.access_ask_errors(a, "upload")
  end

  test "hub_ask through the tool host is refused and opens no card" do
    r =
      ToolHost.call(
        @topic,
        1,
        "hub_ask",
        %{
          "takeaway" => "Grant read-only on the repo?",
          "body" => @blocked_body,
          "options" => [%{"id" => "grant_ro", "label" => "Grant read-only"}, %{"id" => "no", "label" => "No"}],
          "recommended" => "grant_ro"
        },
        @root
      )

    refute r["ok"], inspect(r)
    assert inspect(r) =~ "hub_access_request"
    assert Projection.rows(ToolHost.projection(@topic), "asks") == []
  end
end
