# Load-test instance setup. Run by scripts/loadtest/run.sh inside `MIX_ENV=prod mix run --no-halt`,
# so the instance is the same code as the release, with its own data dir and port.
# It creates one native topic on this edge (its manager jcode session goes through the real
# core -> edge link -> edge runtime path), a git repo for worktrees, and a UI cookie for user lili.
# Writes RUN/setup.json when done. Stays up (--no-halt) until run.sh stops it.
run = System.fetch_env!("LT_RUN")
edge = System.fetch_env!("POLIANKA_EDGE")
repo = Path.join(run, "repo")

unless File.exists?(Path.join(repo, ".git")) do
  File.mkdir_p!(repo)

  {out, 0} =
    System.cmd(
      "sh",
      [
        "-c",
        "cd #{repo} && git init -q -b master && for i in $(seq 1 200); do echo $i > f$i.txt; done && git add . && git -c user.name=lt -c user.email=lt@local commit -qm init"
      ],
      stderr_to_stdout: true
    )

  IO.puts("[setup] repo " <> String.trim(out))
end

# Test-only: nested bwrap cannot run inside the sandbox this harness runs in
# ("bwrap: Failed to make / slave: Operation not permitted"), so daemons run unsandboxed
# here, as in config/test.exs. The sandbox cost is therefore not part of these numbers.
Application.put_env(:polianka, :sandbox, false)
Application.put_env(:polianka, :require_child_sandbox, false)
Application.put_env(:polianka, :require_tool_gate, false)

# Test-only: the default model of a spawn without one is read from Lili's ~/.jcode/config.toml
# first (Edge.Runtime.planned_model). Point it at the test home so sessions use the fake LLM provider
# and never the real Claude API.
Application.put_env(:polianka, :user_jcode_home, Path.join(run, "data/edge/home"))

topic_id = System.get_env("LT_TOPIC", "lt-topic")

result =
  if System.get_env("LT_RESTART") == "1" do
    # hub restart on the same data dir: the topic and its manager already exist; reuse them
    prev = Jason.decode!(File.read!(Path.join(run, "setup.prev.json")))
    %{topic: topic_id, manager: prev["manager"]}
  else
    case Polianka.Topic.create("loadtest", host: edge, id: topic_id, title: "Load test", explicit: true) do
      {:ok, info} -> info
      other -> raise "topic create failed: #{inspect(other)}"
    end
  end

opts =
  Plug.Session.init(store: :cookie, key: "_polianka_elixir", signing_salt: "pe-sess", same_site: "Lax", max_age: 3600)

conn =
  Plug.Test.conn(:get, "/")
  |> Map.put(:secret_key_base, PoliankaWeb.Endpoint.config(:secret_key_base))
  |> Plug.Session.call(opts)
  |> Plug.Conn.fetch_session()
  |> Plug.Conn.put_session(:user, "lili")
  |> Plug.Conn.send_resp(200, "")

cookie = conn.resp_cookies["_polianka_elixir"].value
File.write!(Path.join(run, "cookie.txt"), cookie)
File.chmod!(Path.join(run, "cookie.txt"), 0o600)

json =
  ~s({"topic":"#{result[:topic] || topic_id}","manager":"#{result[:manager]}","edge":"#{edge}","repo":"#{repo}","port":#{System.fetch_env!("POLIANKA_PORT")},"ready_at":"#{DateTime.utc_now() |> DateTime.to_iso8601()}"})

File.write!(Path.join(run, "setup.json"), json)
IO.puts("[setup] topic #{inspect(result)} written to setup.json")

# Test-only command loop in this VM (spawn bursts, message floods, hub reads, kill); see driver.exs.
Code.require_file(Path.join(__DIR__, "driver.exs"))
LoadDriver.start(run, result[:topic] || topic_id, edge, result[:manager])
IO.puts("[setup] driver loop started")
