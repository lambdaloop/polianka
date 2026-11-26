defmodule Polianka.Parity do
  @moduledoc """
  Replay parity support: a SYNTHETIC, deterministic event stream and the canonical form of a
  projection (`Projection.dump/1` as sorted JSON), so the same events can be folded three ways
  (plain `Projection`, `Topic.Server` replay, `Topic.Server` restore from a half checkpoint)
  and compared with each other and with a golden file.

  The stream is generated, never copied from a live `core.db` (that file is never read by tests or
  tasks): ids and timestamps are derived from the index, so a rerun is byte-identical.

      Polianka.Parity.events(:small)  # ~40 events over topics "t_par_a" and "t_par_b"
      Polianka.Parity.events({:big, 3000})
      Polianka.Parity.canonical_json(Projection.dump(st))
  """
  alias Polianka.Projection

  @topic_a "t_par_a"
  @topic_b "t_par_b"

  def topic_a, do: @topic_a
  def topic_b, do: @topic_b

  def golden_dir, do: Path.expand("../parity/golden", __DIR__)
  def golden_path(name), do: Path.join(golden_dir(), name <> ".json")

  @doc "Events as `{topic, event}` pairs in append order (event has no seq: the store assigns it)."
  def events(:small), do: topic_a_events() ++ topic_b_events()

  def events({:big, n}) do
    base = events(:small)

    extra =
      for i <- 1..n do
        s = "s_big#{rem(i, 7)}"

        case rem(i, 5) do
          0 ->
            {@topic_a,
             ev(i, s, "post.created", %{
               "id" => "p_big#{i}",
               "node" => s,
               "takeaway" => "post #{i}",
               "text" => "body #{i}",
               "level" => "info"
             })}

          1 ->
            {@topic_a,
             ev(i, s, "turn.ended", %{"node" => s, "turn" => i, "usage" => %{"input" => i, "output" => rem(i, 13)}})}

          2 ->
            {@topic_a,
             ev(i, s, "ask.created", %{
               "id" => "a_big#{i}",
               "node" => s,
               "takeaway" => "ask #{i}",
               "body" => "?",
               "options" => ["A", "B"],
               "status" => "open"
             })}

          3 ->
            {@topic_b,
             ev(i, s, "ledger.appended", %{
               "entry" => %{"id" => "l_big#{i}", "type" => "decision", "text" => "d#{i}", "status" => "proposed"}
             })}

          4 ->
            {@topic_b,
             ev(i, s, "session.status", %{
               "node" => s,
               "status" => Enum.at(["idle", "running", "waiting_ask"], rem(i, 3))
             })}
        end
      end

    base ++ extra
  end

  defp topic_a_events do
    r = "s_par_root"
    w1 = "s_par_w1"
    w2 = "s_par_w2"

    [
      ev(1, r, "topic.hello", %{
        "topic" => %{"id" => @topic_a, "name" => "parity-a", "title" => "Parity A", "root_session" => r},
        "host" => "h1",
        "gen" => "g1"
      }),
      ev(2, r, "session.spawned", %{
        "session" => %{
          "id" => r,
          "name" => "manager",
          "title" => "Manager",
          "model" => "anthropic/claude",
          "thinking" => "medium",
          "status" => "idle"
        }
      }),
      ev(3, w1, "session.spawned", %{
        "session" => %{
          "id" => w1,
          "name" => "alpha",
          "title" => "Alpha",
          "model" => "openai/gpt",
          "thinking" => "low",
          "status" => "running",
          "parent" => r
        }
      }),
      ev(4, w2, "session.spawned", %{
        "session" => %{
          "id" => w2,
          "name" => "beta",
          "title" => "Beta",
          "model" => "openai/gpt",
          "thinking" => "high",
          "status" => "running",
          "parent" => r
        }
      }),
      ev(5, w1, "input.received", %{"node" => w1, "text" => "start", "source" => "human"}),
      ev(6, w1, "turn.started", %{"node" => w1, "turn" => 1}),
      ev(7, w1, "post.created", %{
        "id" => "p_par1",
        "node" => w1,
        "takeaway" => "Progress",
        "text" => "halfway",
        "level" => "info"
      }),
      ev(8, w1, "ask.created", %{
        "id" => "a_par1",
        "node" => w1,
        "takeaway" => "Pick one",
        "body" => "A or B?",
        "options" => ["A", "B"],
        "status" => "open"
      }),
      ev(9, w1, "session.status", %{"node" => w1, "status" => "waiting_ask"}),
      ev(10, r, "ask.answered", %{"id" => "a_par1", "node" => w1, "answer" => "A", "by" => "lili"}),
      ev(11, w1, "session.status", %{"node" => w1, "status" => "running"}),
      ev(12, w1, "result.created", %{
        "result" => %{"id" => "r_par1", "claim" => "It works", "status" => "proposed"},
        "post" => %{
          "id" => "p_par_r1",
          "node" => w1,
          "text" => "It works",
          "attachments" => [
            %{
              "blob" => String.duplicate("ab", 32),
              "kind" => "image",
              "mime" => "image/png",
              "name" => "plot.png",
              "bytes" => 10
            }
          ]
        }
      }),
      ev(13, r, "ledger.appended", %{
        "entry" => %{"id" => "l_par1", "type" => "decision", "text" => "Use X", "status" => "proposed"}
      }),
      ev(14, r, "ledger.appended", %{
        "entry" => %{"id" => "l_par2", "type" => "constraint", "text" => "No Y", "status" => "proposed"}
      }),
      ev(15, w2, "watch.registered", %{"id" => "w_par1", "name" => "ci", "owner" => w2, "state" => "active"}),
      ev(16, w2, "watch.event", %{"id" => "w_par1", "node" => w2, "text" => "green"}),
      ev(17, w1, "turn.ended", %{"node" => w1, "turn" => 1, "usage" => %{"input" => 100, "output" => 20}}),
      ev(18, w2, "session.paused", %{"node" => w2}),
      ev(19, w2, "session.resumed", %{"node" => w2}),
      ev(20, w2, "post.created", %{
        "id" => "p_par2",
        "node" => w2,
        "takeaway" => "Note",
        "text" => "second",
        "level" => "warn"
      }),
      ev(21, r, "topic.renamed", %{"name" => "parity-a2", "title" => "Parity A (renamed)"}),
      ev(22, w1, "session.completed", %{"node" => w1, "summary" => "done"}),
      ev(23, w2, "session.stopped", %{"node" => w2}),
      ev(24, r, "ask.created", %{
        "id" => "a_par2",
        "node" => r,
        "takeaway" => "More access",
        "irreversible_class" => "access",
        "status" => "open",
        "options" => [%{"id" => "allow", "label" => "Allow"}, %{"id" => "deny", "label" => "Deny"}]
      }),
      ev(25, w1, "post.created", %{
        "id" => "p_par3",
        "node" => w1,
        "takeaway" => "After",
        "text" => "after completion",
        "level" => "info"
      }),
      ev(26, r, "ask.cancelled", %{"id" => "a_par2", "node" => r})
    ]
    |> Enum.map(&{@topic_a, &1})
  end

  defp topic_b_events do
    r = "s_parb_root"

    [
      ev(101, r, "topic.hello", %{
        "topic" => %{"id" => @topic_b, "name" => "parity-b", "title" => "Parity B", "root_session" => r},
        "host" => "h2",
        "gen" => "g1"
      }),
      ev(102, r, "session.spawned", %{
        "session" => %{
          "id" => r,
          "name" => "manager",
          "title" => "Manager B",
          "model" => "anthropic/claude",
          "thinking" => "medium",
          "status" => "idle"
        }
      }),
      ev(103, r, "post.created", %{
        "id" => "p_parb1",
        "node" => r,
        "takeaway" => "Hello",
        "text" => "hi",
        "level" => "info"
      }),
      ev(104, r, "ledger.appended", %{
        "entry" => %{"id" => "l_parb1", "type" => "decision", "text" => "B decision", "status" => "proposed"}
      }),
      ev(105, r, "topic.archived", %{})
    ]
    |> Enum.map(&{@topic_b, &1})
  end

  # i drives the id and the timestamp, so a rerun appends byte-identical events
  defp ev(i, node, type, payload) do
    ts =
      "2026-01-01T" <>
        pad(div(i, 3600) |> rem(24)) <> ":" <> pad(div(i, 60) |> rem(60)) <> ":" <> pad(rem(i, 60)) <> "Z"

    %{
      "id" => "e_par_#{i}",
      "node" => node,
      "gen" => "g1",
      "ts" => ts,
      "received_at" => ts,
      "type" => type,
      "v" => 2,
      "payload" => payload
    }
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  @doc "Fold stored events (maps with topic/seq/rowid, as `EventStore.read` returns them) into a projection."
  def fold(events), do: Enum.reduce(events, Projection.new(), &Projection.apply(&2, &1))

  @doc "Plain fold of `{topic, event}` pairs: numbers seq per topic from 1 and rowid from 1 in order, like the store."
  def fold_pairs(pairs) do
    {_, st} =
      Enum.reduce(pairs, {{%{}, 0}, Projection.new()}, fn {topic, e}, {{seqs, rowid}, st} ->
        seq = Map.get(seqs, topic, 0) + 1
        rowid = rowid + 1
        e = e |> Map.put("topic", topic) |> Map.put("seq", seq) |> Map.put("rowid", rowid)
        {{Map.put(seqs, topic, seq), rowid}, Projection.apply(st, e)}
      end)

    st
  end

  @doc "Only the events of one topic."
  def only(pairs, topic), do: Enum.filter(pairs, &(elem(&1, 0) == topic))

  @doc "Canonical, deterministic JSON of a dump (see `Polianka.Topic.TablesParity.canonical_json/1`)."
  defdelegate canonical_json(dump), to: Polianka.Topic.TablesParity

  @doc "Compare a dump against the named golden file. UPDATE_GOLDEN=1 rewrites it. Returns :ok or {:diff, text}."
  def check_golden(name, dump) do
    json = canonical_json(dump) <> "\n"
    path = golden_path(name)

    cond do
      System.get_env("UPDATE_GOLDEN") in ["1", "true"] ->
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, json)
        :ok

      not File.exists?(path) ->
        {:diff, "no golden #{path}; run `mix parity.capture`"}

      File.read!(path) == json ->
        :ok

      true ->
        {:diff, diff_summary(File.read!(path), json, path)}
    end
  end

  defp diff_summary(old, new, path) do
    o = String.split(old, "\n")
    n = String.split(new, "\n")
    first = Enum.zip(o, n) |> Enum.with_index(1) |> Enum.find(fn {{a, b}, _} -> a != b end)

    where =
      case first do
        {{a, b}, line} -> "first difference at line #{line}:\n  golden: #{a}\n  actual: #{b}"
        nil -> "lengths differ: golden #{length(o)} lines, actual #{length(n)} lines"
      end

    "projection differs from #{path}\n" <>
      where <> "\n(UPDATE_GOLDEN=1 or `mix parity.capture` rewrites it when the change is intended)"
  end
end
