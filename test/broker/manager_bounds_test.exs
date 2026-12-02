defmodule Polianka.Broker.ManagerBoundsTest do
  use ExUnit.Case, async: true
  alias Polianka.Broker.{Glue, ManagerBounds}

  defp req(cls, argv, extra \\ %{}) do
    Map.merge(%{"class" => cls, "argv" => argv, "cwd" => "/work/repo", "paths" => []}, extra)
  end

  defp refused?(r), do: match?({:error, _}, ManagerBounds.check(r))

  test "a request with no command is refused for every class" do
    for cls <- ~w(publish upload data_delete) do
      assert {:error, why} = ManagerBounds.check(req(cls, [], %{"paths" => ["/work/repo/x"]}))
      assert why =~ "no command"
    end
  end

  describe "publish: the pinned remote, no force, delete or mirror" do
    test "a plain push to origin is inside the bounds" do
      assert :ok = ManagerBounds.check(req("publish", ["git", "push", "origin", "main"]))
      assert :ok = ManagerBounds.check(req("publish", ["git", "push", "-u", "origin", "feature"]))
    end

    test "a push wrapped in sh -c is judged as the push it runs" do
      assert :ok = ManagerBounds.check(req("publish", ["sh", "-c", "git push origin main"]))
      assert refused?(req("publish", ["sh", "-c", "git push --force origin main"]))
    end

    test "another remote, no remote, and non-push git commands are outside the bounds" do
      assert {:error, why} = ManagerBounds.check(req("publish", ["git", "push", "upstream", "main"]))
      assert why =~ "pinned remote"
      assert refused?(req("publish", ["git", "push"]))
      assert refused?(req("publish", ["git", "fetch", "origin"]))
    end

    test "force, delete, mirror and all-refs pushes are outside the bounds" do
      for argv <- [
            ["git", "push", "--force", "origin", "main"],
            ["git", "push", "--force-with-lease", "origin", "main"],
            ["git", "push", "-f", "origin", "main"],
            ["git", "push", "--delete", "origin", "tag"],
            ["git", "push", "-d", "origin", "tag"],
            ["git", "push", "--mirror", "origin"],
            ["git", "push", "--all", "origin"],
            ["git", "push", "--prune", "origin"]
          ] do
        assert refused?(req("publish", argv)), "expected refusal for #{inspect(argv)}"
      end
    end

    test "a forced or deleting refspec is outside the bounds" do
      assert refused?(req("publish", ["git", "push", "origin", "+main"]))
      assert refused?(req("publish", ["git", "push", "origin", ":old-branch"]))
    end
  end

  describe "upload: no delete, sync, move, mirror or overwrite flag" do
    test "a plain copy is inside the bounds" do
      assert :ok = ManagerBounds.check(req("upload", ["scp", "out.txt", "host:/dir/out.txt"]))
      assert :ok = ManagerBounds.check(req("upload", ["curl", "-X", "PUT", "-T", "out.txt", "https://h/x"]))
    end

    test "delete, sync, move and mirror options are outside the bounds" do
      for argv <- [
            ["rsync", "-a", "--delete", "dir/", "host:/dir/"],
            ["rsync", "-a", "--delete-after", "dir/", "host:/dir/"],
            ["rsync", "--remove-source-files", "a", "host:/dir/"],
            ["aws", "s3", "sync", "dir", "s3://bucket/dir"],
            ["aws", "s3", "mv", "a", "s3://bucket/a"],
            ["rclone", "mirror", "a", "remote:b"],
            ["curl", "-X", "DELETE", "https://h/x"]
          ] do
        assert refused?(req("upload", argv)), "expected refusal for #{inspect(argv)}"
      end
    end
  end

  describe "data_delete: only inside the topic root, with a path named" do
    test "a delete with a path is inside the bounds" do
      assert :ok = ManagerBounds.check(req("data_delete", ["rm", "x"], %{"paths" => ["/work/repo/x"]}))
    end

    test "a delete with no path is outside the bounds" do
      assert refused?(req("data_delete", ["rm", "x"], %{"paths" => []}))
    end
  end

  describe "live data is always outside the bounds" do
    setup do
      Polianka.Config.put_test(:live_data_dir, "/live/data")
      :ok
    end

    test "a cwd, path or argv word under the live data dir is refused for every class" do
      assert refused?(req("publish", ["git", "push", "origin", "main"], %{"cwd" => "/live/data/proj"}))
      assert refused?(req("upload", ["scp", "/live/data/a.bin", "host:/x"]))
      assert refused?(req("data_delete", ["rm", "y"], %{"paths" => ["/live/data/y"]}))
      assert refused?(req("upload", ["scp", "a", "host:/x"], %{"cwd" => "/live/data"}))
    end

    test "a directory that only shares the name prefix is not live data" do
      assert :ok = ManagerBounds.check(req("upload", ["scp", "a", "host:/x"], %{"cwd" => "/live/data2/proj"}))
    end
  end

  test "other classes and a missing request are never manager classes" do
    assert refused?(req("jobs", ["sbatch", "job.sh"]))
    assert {:error, _} = ManagerBounds.check(nil)
    assert ManagerBounds.classes() == ~w(publish upload data_delete)
  end

  describe "Glue.manager_route: a request inside the bounds is the manager's, outside it is declined by the manager" do
    test "a publish inside the bounds is routed to the manager with once or deny" do
      spec = %{"class" => "publish", "session" => "s1", "options" => [%{"id" => "topic"}]}
      r = req("publish", ["git", "push", "origin", "main"])

      routed = Glue.manager_route(spec, r, "t1", "/none/grants.json")
      assert routed["route"] == "manager"
      assert routed["argv"] == r["argv"]
      assert Enum.map(routed["options"], & &1["id"]) == ["once", "deny"]
    end

    test "a publish outside the bounds goes to the manager decline-only, with the refusal reason and no Lili card" do
      spec = %{"class" => "publish", "session" => "s1", "options" => [%{"id" => "topic"}]}
      r = req("publish", ["git", "push", "--force", "origin", "main"])

      routed = Glue.manager_route(spec, r, "t1", "/none/grants.json")
      assert routed["route"] == "manager"
      assert Enum.map(routed["options"], & &1["id"]) == ["deny"]
      assert {:error, why} = ManagerBounds.check(r)
      assert routed["refusal"] == why
    end

    test "a job outside the topic's access grant goes to the manager decline-only, with the refusal reason" do
      spec = %{"class" => "jobs", "session" => "s1", "options" => [%{"id" => "once"}]}
      r = req("jobs", ["sbatch", "job.sh"])

      routed = Glue.manager_route(spec, r, "t1", "/none/grants.json")
      assert routed["route"] == "manager"
      assert Enum.map(routed["options"], & &1["id"]) == ["deny"]
      assert is_binary(routed["refusal"]) and routed["refusal"] != ""
    end
  end
end
