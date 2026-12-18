defmodule Polianka.Scripts.InstallTest do
  # scripts/doctor.sh and scripts/install.sh, run as a newcomer would, with stub tools and a scratch HOME
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @doctor Path.join(@root, "scripts/doctor.sh")
  @install Path.join(@root, "scripts/install.sh")
  @template Path.join(@root, "rel/polianka-elixir.service.in")

  @required ~w(pixi git python3 flock curl)
  @optional ~w(bwrap jq nc jcode)
  # real programs the scripts themselves need
  @core ~w(uname dirname readlink)

  # a PATH holding only stubs for `tools` plus the core programs
  defp stub_path(dir, tools) do
    bin = Path.join(dir, "bin")
    File.mkdir_p!(bin)

    for t <- tools do
      f = Path.join(bin, t)
      File.write!(f, "#!/bin/sh\nexit 0\n")
      File.chmod!(f, 0o755)
    end

    for t <- @core, real = System.find_executable(t), do: File.ln_s!(real, Path.join(bin, t))
    bin
  end

  defp doctor(dir, tools, args \\ []) do
    env = [
      {"PATH", stub_path(dir, tools)},
      {"HOME", dir},
      {"POLIANKA_DATA", Path.join(dir, "data")},
      {"POLIANKA_TOPICS_DIR", Path.join(dir, "topics")},
      {"POLIANKA_JCODE_BIN", nil}
    ]

    System.cmd(System.find_executable("bash"), [@doctor | args], env: env, stderr_to_stdout: true)
  end

  @tag :tmp_dir
  test "doctor: a missing required tool FAILs with a fix and exit 1", %{tmp_dir: dir} do
    {out, 1} = doctor(dir, (@required -- ["flock"]) ++ @optional ++ ["systemctl"])
    assert out =~ ~r/^FAIL flock: install flock/m
    refute out =~ ~r/^FAIL (?!flock)/m
  end

  @tag :tmp_dir
  test "doctor: every tool present passes with exit 0", %{tmp_dir: dir} do
    {out, 0} = doctor(dir, @required ++ @optional ++ ["systemctl"])
    refute out =~ "FAIL"
    assert out =~ "ok   systemctl --user"
  end

  @tag :tmp_dir
  test "doctor: without systemd it FAILs, and --no-systemd turns that into a warning", %{tmp_dir: dir} do
    {out, 1} = doctor(dir, @required ++ @optional)
    assert out =~ "FAIL systemctl --user"
    {out, 0} = doctor(Path.join(dir, "b"), @required ++ @optional, ["--no-systemd"])
    assert out =~ "warn systemctl --user"
  end

  defp real_path(dir) do
    {out, 0} = System.cmd("realpath", ["-m", dir], env: [{"POLIANKA_HUB_TOKEN", nil}])
    String.trim(out)
  end

  defp install(home, args) do
    env = [
      {"HOME", home},
      {"XDG_CONFIG_HOME", nil},
      {"POLIANKA_PORT", nil},
      {"POLIANKA_BIND", nil},
      {"POLIANKA_USER_DISPLAY_NAME", nil}
    ]

    System.cmd(System.find_executable("bash"), [@install | args], env: env, stderr_to_stdout: true)
  end

  @tag :tmp_dir
  test "install --dry-run prints all seven steps and writes nothing", %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    data = Path.join(dir, "data")
    File.mkdir_p!(home)
    {out, 0} = install(home, ["--dry-run", "--no-systemd", "--data", data, "--port", "8999"])
    for n <- 1..7, do: assert(out =~ "== #{n}/7")
    assert out =~ "would run: env PE_DEPLOY_MODE=direct"
    assert out =~ "http://127.0.0.1:8999"
    assert File.ls!(home) == []
    refute File.exists?(data)
  end

  @tag :tmp_dir
  test "install --name goes to the config file (dry run writes nothing) and a quoted name is refused", %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    data = Path.join(dir, "data")
    File.mkdir_p!(home)
    {out, 0} = install(home, ["--dry-run", "--data", data, "--name", "Ann Lee"])
    real = Path.join(real_path(dir), "data")
    assert out =~ ~s(would write user_display_name = "Ann Lee" to #{real}/config.toml)
    refute File.exists?(data)
    {out, 2} = install(home, ["--dry-run", "--name", ~s(Ann "x")])
    assert out =~ "--name cannot contain"
  end

  @tag :tmp_dir
  test "install --scheduler defaults to none, takes lsf, and refuses anything else", %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    data = Path.join(dir, "data")
    File.mkdir_p!(home)
    real = Path.join(real_path(dir), "data")
    {out, 0} = install(home, ["--dry-run", "--data", data])
    assert out =~ ~s(would write job_scheduler = "none" to #{real}/config.toml)
    {out, 0} = install(home, ["--dry-run", "--data", data, "--scheduler", "lsf"])
    assert out =~ ~s(would write job_scheduler = "lsf" to #{real}/config.toml)
    refute File.exists?(data)
    {out, 2} = install(home, ["--dry-run", "--scheduler", "slurm"])
    assert out =~ "--scheduler must be lsf or none"
  end

  @tag :tmp_dir
  test "write_settings creates the file, adds a missing key and keeps an existing one", %{tmp_dir: dir} do
    file = Path.join(dir, "data/config.toml")

    script = """
    INSTALL_LIB=1 . "$1"
    write_settings "$2" user_display_name "Ann Lee"
    write_settings "$2" user_display_name "Bob"
    printf 'egress = true' >>"$2"
    write_settings "$2" other_key "x"
    """

    {out, 0} =
      System.cmd("bash", ["-c", script, "x", @install, file], env: [{"POLIANKA_DATA", nil}], stderr_to_stdout: true)

    assert out =~ "already sets user_display_name: kept"
    assert File.read!(file) == ~s(user_display_name = "Ann Lee"\negress = true\nother_key = "x"\n)
    assert {:ok, %{"user_display_name" => "Ann Lee", "egress" => true}} = Polianka.Config.Toml.parse(File.read!(file))
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
  end

  @tag :tmp_dir
  test "install keeps an existing unit (even a symlink) without --force-unit", %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    units = Path.join(home, ".config/systemd/user")
    File.mkdir_p!(units)
    mine = Path.join(dir, "my.service")
    File.write!(mine, "[Service]\n")
    unit = Path.join(units, "polianka-elixir.service")
    File.ln_s!(mine, unit)
    {out, 0} = install(home, ["--dry-run", "--data", Path.join(dir, "data")])
    assert out =~ "keeping the existing unit"
    assert {:ok, ^mine} = File.read_link(unit)
    assert File.read!(mine) == "[Service]\n"
  end

  @tag :tmp_dir
  test "the unit template renders with no placeholder left", %{tmp_dir: dir} do
    out = Path.join(dir, "u/polianka-elixir.service")

    script = """
    INSTALL_LIB=1 . "$1"
    ROOT=/srv/polianka PORT=8123 BIND=127.0.0.1 DATA=/srv/data TOPICS=/srv/topics JCODE_BIN=/usr/bin/jcode
    render_unit "$2" "$3"
    JCODE_BIN=
    render_unit "$2" "$3.nojcode"
    """

    {_, 0} =
      System.cmd("bash", ["-c", script, "x", @install, @template, out],
        env: [{"POLIANKA_DATA", nil}],
        stderr_to_stdout: true
      )

    text = File.read!(out)
    refute text =~ "@"
    assert text =~ "Environment=POLIANKA_PORT=8123\n"
    assert text =~ "Environment=POLIANKA_TOPICS_DIR=/srv/topics\n"
    assert text =~ "ExecStart=/srv/polianka/var/releases/current/bin/polianka start\n"
    assert text =~ "Environment=POLIANKA_JCODE_BIN=/usr/bin/jcode\n"
    refute text =~ "POLIANKA_USER_DISPLAY_NAME"
    refute File.read!(out <> ".nojcode") =~ "POLIANKA_JCODE_BIN"
  end

  # doctor --node: stub tools plus a stub `stat` reporting `fs`; curl is the real one so the hub check reaches the
  # network for real
  defp doctor_node(dir, fs, tools, args) do
    bin = stub_path(dir, tools)
    stat = Path.join(bin, "stat")
    File.write!(stat, "#!/bin/sh\necho #{fs}\n")
    File.chmod!(stat, 0o755)
    for t <- ~w(curl tail sed), real = System.find_executable(t), do: File.ln_s!(real, Path.join(bin, t))

    env = [
      {"PATH", bin},
      {"HOME", dir},
      {"POLIANKA_DATA", Path.join(dir, "data")},
      {"POLIANKA_TOPICS_DIR", Path.join(dir, "topics")},
      {"POLIANKA_JCODE_BIN", nil}
    ]

    System.cmd(System.find_executable("bash"), [@doctor, "--node" | args], env: env, stderr_to_stdout: true)
  end

  defmodule Health do
    @moduledoc false
    def init(o), do: o
    def call(conn, _), do: Plug.Conn.send_resp(conn, 200, "ok")
  end

  @node_tools (@required -- ["curl"]) ++ @optional

  @tag :tmp_dir
  test "doctor --node: a topics dir on nfs FAILs, a local one passes, and no unit or port is checked",
       %{tmp_dir: dir} do
    {out, 1} = doctor_node(Path.join(dir, "a"), "nfs", @node_tools, [])
    assert out =~ ~r/^FAIL topics dir .*on nfs/m
    {out, 0} = doctor_node(Path.join(dir, "b"), "ext2/ext3", @node_tools, [])
    assert out =~ ~r/^ok   topics dir/m
    refute out =~ "systemctl"
    refute out =~ ~r/^\S+ +port/m
  end

  @tag :tmp_dir
  test "doctor --node --hub: a hub answering /health is ok, an unreachable one a warning", %{tmp_dir: dir} do
    {:ok, web} = Bandit.start_link(plug: Health, port: 0, ip: :loopback, startup_log: false)
    {:ok, {_, port}} = ThousandIsland.listener_info(web)
    {out, 0} = doctor_node(Path.join(dir, "a"), "ext2/ext3", @node_tools, ["--hub", "http://127.0.0.1:#{port}"])
    assert out =~ ~r/^ok   hub/m
    {out, 0} = doctor_node(Path.join(dir, "b"), "ext2/ext3", @node_tools, ["--hub", "http://127.0.0.1:1"])
    assert out =~ ~r/^warn hub/m
  end

  @tag :tmp_dir
  test "doctor --node without jcode FAILs", %{tmp_dir: dir} do
    {out, 1} = doctor_node(dir, "ext2/ext3", @node_tools -- ["jcode"], [])
    assert out =~ ~r/^FAIL jcode/m
  end

  @tag :tmp_dir
  test "install --node --dry-run prints five steps, no unit, the pair command, and writes nothing", %{tmp_dir: dir} do
    home = Path.join(dir, "home")
    File.mkdir_p!(home)
    {out, 0} = install(home, ["--node", "--hub", "https://h.example", "--dry-run"])
    for n <- 1..5, do: assert(out =~ "== #{n}/5")
    refute out =~ "/7"
    refute out =~ "systemctl"
    refute out =~ "wait for"
    assert out =~ ~r"running: bin/polianka-pair --hub https://h.example --alias \S+ --dry-run"
    assert File.ls!(home) == []
    {out, 2} = install(home, ["--node", "--port", "1"])
    assert out =~ "--node installs no hub"
  end
end
