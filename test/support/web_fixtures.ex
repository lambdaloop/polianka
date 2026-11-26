defmodule PoliankaWeb.Fixtures do
  @moduledoc """
  Test data for the LiveView lanes (L3d). `start_core/0` starts the core processes a web test needs
  (Topics supervisor, PubSub, an event store, Topic config); `seed_topic/2` writes a small topic straight
  into the store, like an imported one (no running Topic.Server until something reads it).

      setup_all do
        PoliankaWeb.Fixtures.start_core()
        :ok
      end

      setup do
        {:ok, PoliankaWeb.Fixtures.seed_topic()}
      end
      # => %{topic: tid, root: "s_root_..", child: "s_child_..", ask: "a_..", result: "r_..", ledger: "l_..", watch: "w_.."}
  """
  import ExUnit.Callbacks, only: [start_supervised!: 1]

  @store :web_fixture_store

  def store, do: @store

  @doc "Call from setup_all. Idempotent per test module."
  def start_core do
    unless Process.whereis(Polianka.Topics),
      do: start_supervised!({DynamicSupervisor, name: Polianka.Topics, strategy: :one_for_one})

    unless Process.whereis(Polianka.PubSub), do: start_supervised!({Phoenix.PubSub, name: Polianka.PubSub})

    unless Process.whereis(@store) do
      dir = tmp_dir!("pe_web")

      start_supervised!(
        {Polianka.EventStore,
         path: Path.join(dir, "core.db"), name: @store, segment_ms: :off, disk_ms: :off, backup_hour: :off}
      )
    end

    Application.put_env(:polianka, Polianka.Topic,
      store: Polianka.EventStore,
      store_name: @store,
      projection: Polianka.Projection,
      blobs: Polianka.Blobs
    )

    :ok
  end

  @doc """
  A fresh, empty temp dir, removed when the calling test (or module, from setup_all) exits.
  The name must be unique across test runs, not just within this VM: `System.unique_integer/1`
  restarts every run, so a dir named after it can be a leftover from an earlier run whose
  store already holds the same topic/event ids (deduped appends, missing rows).
  """
  def tmp_dir!(prefix) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "#{prefix}_#{System.os_time(:nanosecond)}_#{:erlang.unique_integer([:positive])}_#{:rand.uniform(1_000_000_000)}"
      )

    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  @doc "Seed a topic (root + one child, an open ask, a post, a result, a ledger entry, a watch, transcript)."
  def seed_topic(opts \\ []) do
    u = System.unique_integer([:positive])
    tid = opts[:topic] || "t_web#{u}"
    root = "s_root#{u}"
    child = "s_child#{u}"

    ids = %{
      topic: tid,
      root: root,
      child: child,
      ask: "a_#{u}",
      post: "p_#{u}",
      result: "r_#{u}",
      ledger: "l_#{u}",
      watch: "w_#{u}",
      access_ask: "a_acc#{u}"
    }

    evs = [
      ev(root, "topic.hello", %{
        "topic" => %{"id" => tid, "name" => "web-#{u}", "title" => "Web topic #{u}", "root_session" => root},
        "host" => "h",
        "gen" => "g1"
      }),
      ev(root, "session.spawned", %{
        "session" => %{
          "id" => root,
          "name" => "manager",
          "title" => "Manager",
          "model" => "anthropic/claude",
          "thinking" => "medium",
          "status" => "idle"
        }
      }),
      ev(child, "session.spawned", %{
        "session" => %{
          "id" => child,
          "name" => "worker",
          "title" => "Worker",
          "model" => "openai/gpt",
          "thinking" => "low",
          "status" => opts[:child_status] || "running",
          "parent" => root
        }
      }),
      ev(child, "ask.created", %{
        "id" => ids.ask,
        "node" => child,
        "takeaway" => "Pick one",
        "body" => "A or B?",
        "options" => ["A", "B"],
        "status" => "open"
      }),
      ev(child, "ask.created", %{
        "id" => ids.access_ask,
        "node" => child,
        "takeaway" => "More access",
        "irreversible_class" => "access",
        "status" => "open",
        "options" => [
          %{"id" => "allow", "label" => "Allow"},
          %{"id" => "edit", "label" => "Edit"},
          %{"id" => "deny", "label" => "Deny"}
        ]
      }),
      ev(child, "post.created", %{
        "id" => ids.post,
        "node" => child,
        "takeaway" => "Progress",
        "text" => "halfway",
        "level" => "info"
      }),
      ev(child, "result.created", %{
        "result" => %{"id" => ids.result, "claim" => "It works", "status" => "proposed"},
        "post" => %{
          "id" => "p_r#{u}",
          "node" => child,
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
      ev(root, "ledger.appended", %{
        "entry" => %{"id" => ids.ledger, "type" => "decision", "text" => "Use X", "status" => "proposed"}
      }),
      ev(child, "watch.registered", %{"id" => ids.watch, "name" => "ci", "owner" => child, "state" => "active"})
    ]

    {:ok, _} = Polianka.EventStore.append(@store, tid, evs, 5_000)

    n = Keyword.get(opts, :transcript, 5)

    if n > 0 do
      ents =
        for i <- 1..n do
          {"transcript_entry", "#{child}/e#{i}", child,
           %{
             "node" => child,
             "entry_id" => "e#{i}",
             "ord" => i,
             "ts" => "2026-01-01T00:00:0#{rem(i, 10)}Z",
             "kind" => "message",
             "role" => if(rem(i, 2) == 1, do: "user", else: "assistant"),
             "body" => %{"text" => "msg #{i}"}
           }}
        end

      :ok = normalize(Polianka.EventStore.entity_put_many(@store, ents, 5_000))
    end

    ids
  end

  defp normalize(:ok), do: :ok
  defp normalize({:ok, _}), do: :ok
  defp normalize(e), do: e

  @doc "An event map for `EventStore.append` / `Topic.append`."
  def ev(node, type, payload) do
    %{
      "id" => "e_#{System.unique_integer([:positive])}",
      "node" => node,
      "gen" => "g1",
      "ts" => "2026-01-01T00:00:00Z",
      "type" => type,
      "v" => 2,
      "payload" => payload
    }
  end
end
