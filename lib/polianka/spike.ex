defmodule Polianka.Spike do
  @moduledoc "Spike harness helpers (§12). Not part of the product."
  alias Polianka.Session.Server

  @fake """
  [provider]
  default_provider = "fake"
  default_model = "fake"

  [providers.fake]
  type = "openai-compatible"
  base_url = "http://127.0.0.1:18901/v1"
  auth = "none"
  default_model = "fake"
  requires_api_key = false

  [[providers.fake.models]]
  id = "fake"
  """

  def root, do: System.get_env("PE_SPIKE_ROOT", "/tmp/pe-spike")
  def run_root, do: System.get_env("PE_RUN_ROOT", "/tmp/pe-run")
  def jcode_bin, do: System.get_env("PE_JCODE_BIN") || Path.expand("~/.jcode/builds/versions/3780cbe6c/jcode")

  def repo do
    r = Path.expand("var/worktrees/spike-repo", File.cwd!())
    unless File.dir?(Path.join(r, ".git")) do
      File.mkdir_p!(r)
      sh!("cd #{r} && git init -q -b main && for i in $(seq 1 200); do echo $i > f$i.txt; done && git add . && git -c user.name=spike -c user.email=spike@local commit -qm init")
    end
    r
  end

  def opts(id, extra \\ []) do
    home = Path.join(root(), "#{id}/home")
    File.mkdir_p!(home)
    File.write!(Path.join(home, "config.toml"), @fake)
    cwd = Keyword.get(extra, :cwd, repo())
    Keyword.merge([id: id, home: home, run: Path.join(run_root(), id), cwd: cwd, jcode_bin: jcode_bin(),
      policy: %{writes: [cwd], enabled: ~w(bash write read edit)}], extra)
  end

  def start(id, extra \\ []) do
    {:ok, pid} = DynamicSupervisor.start_child(Polianka.Sessions, {Server, opts(id, extra)})
    wait(fn -> match?(%{status: :idle}, safe_info(id)) end, 60_000)
    pid
  end

  def safe_info(id), do: (try do Server.info(id) catch _, _ -> nil end)

  def wait(f, timeout, step \\ 100) do
    deadline = System.monotonic_time(:millisecond) + timeout
    Stream.repeatedly(fn -> f.() || (Process.sleep(step); false) end)
    |> Enum.find(fn ok -> ok || System.monotonic_time(:millisecond) > deadline end)
    f.() || raise "timed out after #{timeout} ms"
  end

  def turns(id), do: safe_info(id)[:turns] || 0
  def wait_turns(id, n, timeout), do: wait(fn -> turns(id) >= n end, timeout)

  def sh!(cmd) do
    {out, code} = System.cmd("sh", ["-c", cmd], stderr_to_stdout: true)
    if code != 0, do: raise("#{cmd}: #{out}")
    out
  end

  def stats(us) do
    ms = fn v -> v && Float.round(v / 1000, 2) end
    %{n: length(us), p50_ms: ms.(Polianka.Metrics.pct(us, 50)), p99_ms: ms.(Polianka.Metrics.pct(us, 99)), max_ms: ms.(Enum.max(us, fn -> nil end))}
  end

  def report(path, data), do: File.write!(path, JSON.encode!(data))
end
