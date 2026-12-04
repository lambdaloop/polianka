defmodule Polianka.Scripts.HubCoreOnlySwitchTest do
  # scripts/hub-core-only-switch.sh on a scratch unit dir with fake systemctl, deploy, restart and check, and a
  # throwaway-port fake hub for the roles check. Never the live unit.
  use ExUnit.Case, async: true

  @script Path.expand("scripts/hub-core-only-switch.sh")

  # systemctl: logs its args; `show` prints the Environment= of the unit file and its drop-ins, like systemd.
  @systemctl ~S"""
  #!/usr/bin/env bash
  echo "systemctl $*" >> "$FAKE_LOG"
  if [ "$1" = show ]; then
    { cat "$SWITCH_UNIT_DIR/polianka-elixir.service"; cat "$SWITCH_UNIT_DIR"/polianka-elixir.service.d/*.conf 2>/dev/null; } |
      sed -n 's/^Environment=//p' | tr '\n' ' '
    echo "POLIANKA_PORT=$FAKE_PORT"
  fi
  """

  @deploy ~S"""
  #!/usr/bin/env bash
  echo "deploy $* mode=$PE_DEPLOY_MODE" >> "$FAKE_LOG"
  mkdir -p "$FAKE_BASE/rels/new/bin"; printf '#!/bin/sh\n' > "$FAKE_BASE/rels/new/bin/polianka"; chmod +x "$FAKE_BASE/rels/new/bin/polianka"
  echo "$1" > "$FAKE_BASE/rels/new/.commit"
  echo "built: $FAKE_BASE/rels/new"
  """

  @check ~S"""
  #!/usr/bin/env bash
  echo "check $POLIANKA_RELEASE" >> "$FAKE_LOG"
  exit "${FAKE_CHECK_RC:-0}"
  """

  @restart ~S"""
  #!/usr/bin/env bash
  echo "restart $* current=$(readlink -f "$FAKE_BASE/rels/current")" >> "$FAKE_LOG"
  if [ "$1" = --check ]; then exit 0; fi
  exit "${FAKE_RESTART_RC:-0}"
  """

  @hub ~S"""
  import http.server, json, os, sys
  class H(http.server.BaseHTTPRequestHandler):
      def do_GET(self):
          b = json.dumps({"ok": True, "roles": os.environ["FAKE_ROLES"].split(",")}).encode()
          self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
      def log_message(self, *a): pass
  s = http.server.HTTPServer(("127.0.0.1", 0), H)
  print(s.server_address[1], flush=True)
  s.serve_forever()
  """

  @old_unit "[Service]\nEnvironment=POLIANKA_ROLE=core,edge\nEnvironment=POLIANKA_PORT=8452\n"
  @new_unit "[Service]\nEnvironment=POLIANKA_ROLE=core\nEnvironment=POLIANKA_PORT=8452\n"

  setup do
    base = Path.join(System.tmp_dir!(), "pe-sw-#{System.unique_integer([:positive])}")
    units = Path.join(base, "units")
    File.mkdir_p!(Path.join(units, "polianka-elixir.service.d"))
    File.write!(Path.join(units, "polianka-elixir.service"), @old_unit)
    File.write!(Path.join(units, "polianka-elixir.service.d/data.conf"), "[Service]\nEnvironment=POLIANKA_DATA=/d\n")
    File.write!(Path.join(base, "rel.service"), @new_unit)
    File.mkdir_p!(Path.join(base, "rels/old"))
    File.write!(Path.join(base, "rels/old/.commit"), "old\n")
    File.ln_s!(Path.join(base, "rels/old"), Path.join(base, "rels/current"))

    fakes =
      for {name, body} <- [systemctl: @systemctl, deploy: @deploy, check: @check, restart: @restart] do
        p = Path.join(base, "#{name}")
        File.write!(p, body)
        File.chmod!(p, 0o755)
        {name, p}
      end

    File.write!(Path.join(base, "hub.py"), @hub)
    on_exit(fn -> File.rm_rf(base) end)

    env = [
      {"SWITCH_UNIT_DIR", units},
      {"SWITCH_SYSTEMCTL", fakes[:systemctl]},
      {"SWITCH_DEPLOY", fakes[:deploy]},
      {"SWITCH_CHECK", fakes[:check]},
      {"SWITCH_RESTART", fakes[:restart]},
      {"SWITCH_RELEASES", Path.join(base, "rels")},
      {"SWITCH_REL_UNIT", Path.join(base, "rel.service")},
      {"FAKE_LOG", Path.join(base, "calls.log")},
      {"FAKE_BASE", base}
    ]

    %{base: base, units: units, env: env}
  end

  defp hub(roles) do
    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        args: ["-u", "-c", @hub],
        env: [{~c"FAKE_ROLES", String.to_charlist(roles)}]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["#{pid}"], env: [], stderr_to_stdout: true) end)

    receive do
      {^port, {:data, d}} -> d |> String.trim() |> String.to_integer()
    after
      10_000 -> flunk("fake hub did not start")
    end
  end

  defp switch(c, args, extra \\ []) do
    port = hub(Keyword.get(extra, :roles, "core"))
    env = c.env ++ [{"FAKE_PORT", "#{port}"} | Keyword.get(extra, :env, [])]
    System.cmd("bash", [@script | args], env: env, stderr_to_stdout: true)
  end

  defp calls(c) do
    case File.read(Path.join(c.base, "calls.log")) do
      {:ok, log} -> log
      {:error, :enoent} -> ""
    end
  end

  defp unit(c), do: File.read!(Path.join(c.units, "polianka-elixir.service"))
  defp baks(c), do: c.units |> File.ls!() |> Enum.filter(&String.contains?(&1, ".bak-"))
  defp current(c), do: c.base |> Path.join("rels/current") |> File.read_link!()

  test "dry run prints every step and changes nothing", c do
    {out, 0} = switch(c, ["--dry-run", "HEAD"])
    for n <- 1..7, do: assert(out =~ ~r/^\d\d:\d\d:\d\dZ #{n} /m)
    assert out =~ "-Environment=POLIANKA_ROLE=core,edge"
    assert unit(c) == @old_unit
    assert baks(c) == []
    assert calls(c) == ""
  end

  test "switches: check on the new release, unit backed up and replaced, drop-ins kept, restart, roles core", c do
    {out, 0} = switch(c, ["HEAD"])
    {sha, 0} = System.cmd("git", ["rev-parse", "HEAD"], env: [])
    sha = String.trim(sha)
    assert unit(c) == @new_unit
    assert [bak] = baks(c)
    assert File.read!(Path.join(c.units, bak)) == @old_unit
    assert File.exists?(Path.join(c.units, "polianka-elixir.service.d/data.conf"))
    assert current(c) == Path.join(c.base, "rels/new")
    assert c.base |> Path.join("rels/current.prev") |> File.read_link!() == Path.join(c.base, "rels/old")
    log = calls(c)
    assert log =~ "deploy #{sha} mode=build"
    assert log =~ "check #{c.base}/rels/new/bin/polianka"
    assert log =~ "systemctl daemon-reload"
    assert log =~ "restart #{sha} current=#{c.base}/rels/new"
    assert out =~ ~r/^\d\d:\d\d:\d\dZ done: hub runs core only/m
  end

  test "a failed core-only check stops before anything changes", c do
    {out, 1} = switch(c, ["HEAD"], env: [{"FAKE_CHECK_RC", "1"}])
    assert out =~ "STOP: core-only check failed"
    assert unit(c) == @old_unit
    assert baks(c) == []
    refute calls(c) =~ "systemctl"
    assert current(c) == Path.join(c.base, "rels/old")
  end

  test "a failed restart restores the unit and the release, reloads and restarts again", c do
    {out, 1} = switch(c, ["HEAD"], env: [{"FAKE_RESTART_RC", "1"}])
    assert out =~ "7 rollback: restart or health failed"
    assert unit(c) == @old_unit
    assert current(c) == Path.join(c.base, "rels/old")
    log = calls(c)
    assert log =~ ~r/systemctl daemon-reload.*systemctl daemon-reload/s
    assert log =~ "systemctl restart polianka-elixir"
    assert log =~ "restart --check"
    assert out =~ "healthy on the restored unit"
  end

  test "a drop-in that still sets the edge role rolls back before any restart", c do
    File.write!(
      Path.join(c.units, "polianka-elixir.service.d/role.conf"),
      "[Service]\nEnvironment=POLIANKA_ROLE=core,edge\n"
    )

    {out, 1} = switch(c, ["HEAD"])
    assert out =~ "effective POLIANKA_ROLE is 'core,edge'"
    assert unit(c) == @old_unit
    refute calls(c) =~ ~r/^restart [0-9a-f]{40}/m
    assert current(c) == Path.join(c.base, "rels/old")
  end

  test "healthy but still serving the edge role rolls back", c do
    {out, 1} = switch(c, ["HEAD"], roles: "core,edge")
    assert out =~ "roles are not [\"core\"]"
    assert unit(c) == @old_unit
  end
end
