defmodule Polianka.ConfigTest do
  use ExUnit.Case, async: false
  alias Polianka.Config
  alias Polianka.Config.{Schema, Toml}

  @moduletag :tmp_dir

  describe "schema" do
    test "keys are unique and every default passes its own validation" do
      names = Enum.map(Schema.keys(), & &1.name)
      assert names == Enum.uniq(names)

      for k <- Schema.keys(), k.scopes != [:test], is_number(k.default) do
        assert {:ok, _} = Config.validate(%{Atom.to_string(k.name) => k.default}), "default of #{k.name}"
      end
    end

    test "every key has a description, not its own name, and test-only keys are named test_*" do
      for k <- Schema.keys() do
        name = Atom.to_string(k.name)
        assert String.length(k.doc) > 15 and k.doc != String.replace(name, "_", " "), "doc of #{name}"
        if k.scopes == [:test], do: assert(String.starts_with?(name, "test_"), "#{name} is test-only")
      end
    end

    test "unknown key raises" do
      assert_raise ArgumentError, ~r/unknown config key/, fn -> Config.get(:no_such_key_at_all) end
    end
  end

  describe "parity with the constants that moved" do
    # old call-site defaults, taken from the `Application.get_env(:polianka, k, default)` sites
    @old %{
      ack_clear_ms: 5000,
      actions_call_timeout: 2_500,
      auth_refresh_ms: 2_000,
      backup_hours: [3],
      broker_git_ms: 3_000,
      catalog_refresh_ms: 4_000,
      doc_fetch_timeout_ms: 15_000,
      fsync_dir_ms: 20_000,
      git_kill_grace_ms: 5_000,
      git_stale_lock_s: 60,
      jcode_bin_check_ms: 5_000,
      max_upload_bytes: 200 * 1024 * 1024,
      outbox_deadline_ms: 600_000,
      pend_confirm_ms: 8_000,
      ping_every_s: 60,
      restore_model_wait_ms: 180_000,
      resume_ack_ms: 40_000,
      test_session_stall_ms: 120_000,
      tool_deadline_ms: 100_000,
      view_base_url: "http://127.0.0.1:8442",
      web_view_after_s: 60,
      worktree_spares_cap: 8
    }

    test "schema default equals the old constant" do
      for {k, old} <- @old, do: assert(Schema.get(k).default == old, "#{k}")
    end
  end

  describe "resolution" do
    test "put_test wins, is process-local and visible to callers" do
      refute Config.get(:ack_clear_ms) == 7
      Config.put_test(:ack_clear_ms, 7)
      assert Config.get(:ack_clear_ms) == 7
      assert Config.source(:ack_clear_ms) == :test
      assert Task.async(fn -> Config.get(:ack_clear_ms) end) |> Task.await() == 7
      other = spawn_link_get(:ack_clear_ms)
      refute other == 7
    end

    test "put_test registers its erase with the test_helper hook, and works with no hook" do
      hk = {Config, :test_on_exit}
      hook = :persistent_term.get(hk)
      on_exit(fn -> :persistent_term.put(hk, hook) end)
      me = self()

      :persistent_term.put(hk, fn pk -> send(me, {:erase, pk}) end)
      Config.put_test(:ack_clear_ms, 9)
      assert_received {:erase, {Config, :test, ^me, :ack_clear_ms}}

      :persistent_term.erase(hk)
      assert Config.put_test(:model_prices, %{}) == :ok
    end

    test "lib has no ExUnit reference on the config path" do
      refute File.read!("lib/polianka/config.ex") =~ "ExUnit.Callbacks"
    end

    test "app env sits above the default" do
      Application.put_env(:polianka, :report_seen_ms, 1234)
      on_exit(fn -> Application.delete_env(:polianka, :report_seen_ms) end)
      assert Config.get(:report_seen_ms) == 1234
      assert Config.source(:report_seen_ms) == :app_env
    end

    defp spawn_link_get(k) do
      parent = self()
      spawn_link(fn -> send(parent, {:v, Config.get(k)}) end)
      receive do: ({:v, v} -> v)
    end
  end

  describe "toml" do
    test "subset parses" do
      assert {:ok, m} = Toml.parse("# c\n[a]\nx = 1_000\ny = \"s # not comment\" # c\nz = [1, 2]\nb = true\n")
      assert m == %{"x" => 1000, "y" => "s # not comment", "z" => [1, 2], "b" => true}
    end

    test "error names the line" do
      assert {:error, "line 2: " <> _} = Toml.parse("a = 1\nnonsense\n")
    end
  end

  describe "layers" do
    test "project over user, files over default; bad layer rejected whole, last good stays", %{tmp_dir: d} do
      user = Path.join(d, "user.toml")
      proj = Path.join(d, "proj.toml")
      files = [project: proj, user: user]
      File.write!(user, "ack_clear_ms = 111\nping_every_s = 5\n")
      File.write!(proj, "ack_clear_ms = 222\n")
      assert :ok = Config.reload(files)
      on_exit(fn -> Config.reload(project: nil, user: nil) end)

      assert Config.get(:ack_clear_ms) == 222
      assert Config.source(:ack_clear_ms) == :project
      assert Config.get(:ping_every_s) == 5
      assert Config.source(:ping_every_s) == :user

      # one bad line rejects the whole project file; the previous project layer stays
      File.write!(proj, "ack_clear_ms = 333\nping_every_s = -4\n")
      assert {:error, %{project: [msg]}} = Config.reload(files)
      assert msg =~ "below the minimum"
      assert Config.get(:ack_clear_ms) == 222
      assert Config.errors() |> Map.has_key?(:project)

      # a good file clears the error
      File.write!(proj, "ack_clear_ms = 333\n")
      assert :ok = Config.reload(files)
      assert Config.get(:ack_clear_ms) == 333
      assert Config.errors() == %{}
    end

    test "validation: type, unknown key, test-only scope" do
      assert {:error, errs} = Config.validate(%{"ack_clear_ms" => "x", "nope_key" => 1, "test_audit_module" => "A"})
      assert Enum.any?(errs, &(&1 =~ "expected ms"))
      assert Enum.any?(errs, &(&1 =~ "unknown key"))
      assert Enum.any?(errs, &(&1 =~ "not settable"))
    end

    test "every declared type has a validation clause" do
      for {t, good, bad} <- [
            {:ms, 1, "1"},
            {:seconds, 1, 1.5},
            {:int, 1, nil},
            {:bool, true, 1},
            {:string, "a", :a},
            {:path, "/a", 1},
            {:list, [1], %{}},
            {:map, %{}, []},
            {:any, %{"x" => [1]}, :never},
            {:module, Polianka.Config, "Polianka.Config"},
            {:fun, &Polianka.Config.get/1, :get}
          ] do
        assert Config.type_ok?(t, good), "#{t} accepts #{inspect(good)}"
        if t != :any, do: refute(Config.type_ok?(t, bad), "#{t} rejects #{inspect(bad)}")
      end

      for k <- Schema.keys(),
          not is_nil(k.default),
          k.type == :fun or not is_function(k.default),
          do: assert(Config.type_ok?(k.type, k.default), "default of #{k.name}")
    end

    test "an :any key is accepted from a user file layer whatever its value" do
      assert {:ok, %{host_id: "h1", locality: "remote"}} = Config.validate(%{"host_id" => "h1", "locality" => "remote"})
    end

    test "loader reloads when the file changes", %{tmp_dir: d} do
      f = Path.join(d, "u.toml")
      File.write!(f, "ack_clear_ms = 10\n")
      on_exit(fn -> Config.reload(project: nil, user: nil) end)
      {:ok, pid} = Polianka.Config.Loader.start_link(name: nil, files: [user: f], poll_ms: 20)
      assert Config.get(:ack_clear_ms) == 10
      File.write!(f, "ack_clear_ms = 20_000\n")
      Process.sleep(150)
      assert Config.get(:ack_clear_ms) == 20_000
      GenServer.stop(pid)
    end
  end

  describe "topic layer" do
    test "scope refusal: a user-only key cannot be overridden for a topic" do
      assert {:error, msg} = Config.validate_topic("ack_clear_ms", 7)
      assert msg =~ "not settable"
      assert {:ok, :tool_deadline_ms} = Config.validate_topic("tool_deadline_ms", 7)
      assert {:error, _} = Config.validate_topic("tool_deadline_ms", -1)
      assert {:error, _} = Config.validate_topic("no_such_key", 1)
    end

    test "topic override beats project and user, only for that topic" do
      Config.put_topic("tl_a", %{tool_deadline_ms: 42})
      on_exit(fn -> Config.put_topic("tl_a", %{}) end)
      assert Config.get(:tool_deadline_ms, topic: "tl_a") == 42
      assert Config.source(:tool_deadline_ms, topic: "tl_a") == :topic
      assert Config.get(:tool_deadline_ms, topic: "tl_b") == Config.get(:tool_deadline_ms)
      refute Config.source(:tool_deadline_ms) == :topic
      # a key without the topic scope ignores overrides
      assert Config.get(:ack_clear_ms, topic: "tl_a") == Config.get(:ack_clear_ms)
      Config.put_topic("tl_a", %{})
      assert Config.topic_overrides("tl_a") == %{}
    end

    test "test override still wins over the topic layer" do
      Config.put_topic("tl_c", %{tool_deadline_ms: 42})
      on_exit(fn -> Config.put_topic("tl_c", %{}) end)
      Config.put_test(:tool_deadline_ms, 9)
      assert Config.get(:tool_deadline_ms, topic: "tl_c") == 9
    end
  end

  describe "user file writer" do
    test "write_user edits one key, keeps comments, removes on nil", %{tmp_dir: d} do
      f = Path.join(d, "u.toml")
      File.write!(f, "# mine\nping_every_s = 5\n")
      Application.put_env(:polianka, :config_user_file, f)

      on_exit(fn ->
        Application.delete_env(:polianka, :config_user_file)
        Config.reload(project: nil, user: nil)
      end)

      assert :ok = Config.write_user(:ack_clear_ms, 123)
      assert File.read!(f) =~ "# mine"
      assert File.read!(f) =~ "ack_clear_ms = 123"
      assert Config.get(:ack_clear_ms) == 123
      assert Config.source(:ack_clear_ms) == :user
      assert :ok = Config.write_user(:ack_clear_ms, nil)
      refute File.read!(f) =~ "ack_clear_ms"
      assert {:error, _} = Config.write_user(:ack_clear_ms, -5)
    end
  end

  describe "model prices" do
    test "one table prices both the cost meter and the sub-call catalog" do
      alias Polianka.EdgeLink.Native.Cost

      assert Cost.price("anthropic", "claude-haiku-5-5") == {0.1, 0.5, 0.01}
      assert Cost.price(nil, "gpt-5.4-mini") == {0.75, 4.5, 0.075}
      assert Cost.price("anthropic", "claude-opus-5-5[1m]") == {4, 20, 0.2}
      assert Cost.price("anthropic", "claude-unknown") == nil

      assert [
               %{id: "claude-haiku-5-5", cost: %{input: 0.1, output: 0.5, cache_read: 0.01, cache_write: 0.125}},
               %{id: "gpt-5-mini", cost: %{input: 0.25, output: 2.0, cache_read: 0.025, cache_write: +0.0}}
             ] =
               Polianka.Subcall.Models.catalog()
    end

    test "a user price override reaches the cost meter" do
      alias Polianka.EdgeLink.Native.Cost

      Config.put_test(:model_prices, %{"claude-haiku-5-5" => [1, 2, 3]})
      assert Cost.price("anthropic", "claude-haiku-5-5") == {1, 2, 3}
    end
  end

  describe "repos group" do
    test "Config.repo reads one field of the repo's entry, nil when absent" do
      Config.put_test(:repos, %{"/r/a" => %{"main_branch" => "trunk", "land_check" => "make ci"}})
      assert Config.repo("/r/a", :main_branch) == "trunk"
      assert Config.repo("/r/a", :land_check) == "make ci"
      assert Config.repo("/r/a", :env_links) == nil
      assert Config.repo("/r/other", :main_branch) == nil
    end
  end
end
