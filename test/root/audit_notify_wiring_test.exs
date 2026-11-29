defmodule Polianka.Root.AuditNotifyWiringTest do
  use ExUnit.Case, async: true

  alias Polianka.Edge.Runtime.Roots
  alias Polianka.Root.Server.Sweeps

  # stands in for the session runtime module: send_message(sid, text)
  defmodule FakeRuntime do
    def send_message(sid, text), do: send(:audit_notify_test, {:told, sid, text})
  end

  def sessions, do: [%{"id" => "s1", "name" => "one", "write" => []}]
  def emit(_, _, _), do: :ok

  @tag :tmp_dir
  test "the audit option carries a notify callback that messages the suspect", %{tmp_dir: dir} do
    File.mkdir_p!(Path.join(dir, ".git"))
    assert %{notify: {Roots, :root_audit_notify, [FakeRuntime]}} = Roots.audit_opt(dir, "t1", FakeRuntime)

    Process.register(self(), :audit_notify_test)
    Roots.root_audit_notify(FakeRuntime, "s1", "polianka.audit", "stop it", %{})
    assert_receive {:told, "s1", "stop it"}
  end

  @tag :tmp_dir
  test "a swept audit passes the notify callback to the scan", %{tmp_dir: dir} do
    git = fn args ->
      {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}])
    end

    git.(["init", "-q"])
    git.(["config", "user.email", "t@t"])
    git.(["config", "user.name", "t"])
    File.write!(Path.join(dir, "a.txt"), "1\n")
    git.(["add", "."])
    git.(["commit", "-qm", "init"])
    File.write!(Path.join(dir, "a.txt"), "2\n")

    me = self()

    a = %{
      repo: dir,
      sessions: {__MODULE__, :sessions, []},
      emit: {__MODULE__, :emit, []},
      notify: {__MODULE__, :note, [me]}
    }

    Sweeps.audit_now(%{root_sid: "root", obl: %{}}, "s1", a, 1_700_000_000_000)
    assert_receive {:"$gen_call", from, {:audit_swap, _}}, 5_000
    GenServer.reply(from, [])
    assert_receive {:noted, "s1", "polianka.audit", text, _}, 5_000
    assert text =~ "a.txt"
  end

  def note(pid, sid, kind, text, meta), do: send(pid, {:noted, sid, kind, text, meta})
end
