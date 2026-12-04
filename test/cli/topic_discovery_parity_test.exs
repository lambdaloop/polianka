defmodule Polianka.CLI.TopicDiscoveryParityTest do
  @moduledoc """
  Parity of `polianka topic list` (what `pjcode topics --json` prints) with the discovery jcode's /topic picker used
  before step 18b (jcode commit 3780cbe6c, `discover_topics`): read `<folder>/dev/topics/*/sessions.json`, take the
  root session of each registry for the name, newest `updated_at` first, registries without a root session or name skipped.
  The fixture folder holds registries; the same topics are fed to the new path as live manager sessions.
  """
  use ExUnit.Case, async: false
  alias Polianka.CLI.Open

  defmodule Api do
    def sessions, do: :persistent_term.get({__MODULE__, :sessions}, [])
    def put(v), do: :persistent_term.put({__MODULE__, :sessions}, v)
  end

  # the old discovery, ported from jcode's Rust: rows {id, name, updated} for one folder
  defp old_discovery(folder) do
    for dir <- File.ls!(Path.join(folder, "dev/topics")) |> Enum.sort(),
        {:ok, text} <- [File.read(Path.join([folder, "dev/topics", dir, "sessions.json"]))],
        {:ok, reg} <- [JSON.decode(text)],
        id = reg["topic"] || "",
        root = Enum.find(reg["sessions"] || [], &(&1["id"] == reg["root_session"])),
        root != nil,
        name = root["name"] || "",
        id != "" and name != "" do
      %{id: id, name: name, updated: max(reg["updated_at"] || "", root["updated_at"] || "")}
    end
    |> Enum.sort_by(& &1.updated, :desc)
  end

  setup do
    tmp = Path.join(System.tmp_dir!(), "topic-parity-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)

    on_exit(fn ->
      File.rm_rf(tmp)
      :persistent_term.erase({Api, :sessions})
    end)

    regs = [
      {"motobs", "t_moto", "2026-11-23T10:00", "elixir"},
      {"old-one", "t_old", "2026-11-20T10:00", "elixir"},
      {"mid", "t_mid", "2026-11-22T08:30", "elixir"}
    ]

    for {name, id, at, _} <- regs do
      dir = Path.join([tmp, "dev/topics", name])
      File.mkdir_p!(dir)

      reg = %{
        "topic" => id,
        "root_session" => "s_" <> id,
        "updated_at" => at,
        "sessions" => [
          %{"id" => "s_" <> id, "name" => name, "harness" => "jcode", "updated_at" => at},
          %{"id" => "k_" <> id, "name" => "kid"}
        ]
      }

      File.write!(Path.join(dir, "sessions.json"), JSON.encode!(reg))
    end

    # a registry without a root session and a nameless one: both skipped by the old discovery
    File.mkdir_p!(Path.join(tmp, "dev/topics/broken"))

    File.write!(
      Path.join(tmp, "dev/topics/broken/sessions.json"),
      JSON.encode!(%{"topic" => "t_x", "root_session" => "none", "sessions" => []})
    )

    Api.put(
      for {name, id, at, _} <- regs do
        %{
          "id" => "s_" <> id,
          "role" => "manager",
          "status" => "idle",
          "cwd" => tmp,
          "slug" => name,
          "topic" => id,
          "updated_at" => at
        }
      end ++
        [
          %{
            "id" => "s_far",
            "role" => "manager",
            "status" => "idle",
            "cwd" => "/elsewhere",
            "slug" => "far",
            "topic" => "t_far",
            "updated_at" => "2026-11-24T00:00"
          },
          %{
            "id" => "s_done",
            "role" => "manager",
            "status" => "complete",
            "cwd" => tmp,
            "slug" => "done",
            "topic" => "t_done",
            "updated_at" => "2026-11-25T00:00"
          }
        ]
    )

    %{tmp: tmp, opts: [api: Api, state_dir: Path.join(tmp, "state"), host: "edge1", wait_ms: 0]}
  end

  test "the topic list of a fixture folder equals the old discovery rows", %{tmp: tmp, opts: opts} do
    old = old_discovery(tmp)
    assert Enum.map(old, & &1.name) == ["motobs", "mid", "old-one"]

    rows = Open.list(tmp, opts)
    assert Enum.map(rows, & &1.slug) == Enum.map(old, & &1.name)
    assert Enum.map(rows, & &1.topic) == Enum.map(old, & &1.id)
    assert Enum.map(rows, & &1.updated) == Enum.map(old, & &1.updated)
  end

  test "pjcode topics --json prints those rows with name, label, detail and cwd", %{tmp: tmp, opts: opts} do
    {:print, tsv} = Open.list_text(tmp, opts)
    fake = Path.join(tmp, "polianka")

    File.write!(
      fake,
      "#!/usr/bin/env bash\nif [[ \"$1 $2\" == \"topic list\" ]]; then printf '%s\\n' \"$FAKE_LIST\"; fi\n"
    )

    File.chmod!(fake, 0o755)
    bin = Path.expand("bin/pjcode")

    {out, 0} =
      System.cmd("bash", [bin, "topics", "--json", "--cwd", tmp],
        env: [
          {"PJCODE_POLIANKA", fake},
          {"FAKE_LIST", tsv},
          {"POLIANKA_TOPICS_DIR", Path.join(tmp, "no-topics")}
        ]
      )

    rows = JSON.decode!(out)

    assert Enum.map(rows, & &1["name"]) == Enum.map(old_discovery(tmp), & &1.name)

    assert Enum.all?(
             rows,
             &(&1["cwd"] == tmp and &1["label"] == &1["name"] and &1["detail"] =~ "elixir idle 2026-11-2")
           )
  end
end
