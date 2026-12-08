defmodule Polianka.Broker.MasksTest do
  @moduledoc "The masks: the node cookies, node.env and control sockets are hidden from host commands; nothing is refused."
  use ExUnit.Case, async: true
  alias Polianka.Broker.{Confine, Masks}

  @moduletag :tmp_dir

  setup ctx do
    home = Polianka.TestPaths.real(Path.join(ctx.tmp_dir, "home"))
    group = Path.join(ctx.tmp_dir, "groups/g/home/me") |> tap(&File.mkdir_p!/1) |> Polianka.TestPaths.real()
    File.mkdir_p!(home)
    File.write!(Path.join(home, ".erlang.cookie"), "c")
    File.write!(Path.join(group, ".erlang.cookie"), "g")
    %{home: home, group: group}
  end

  test "the built-in masks stay, and config adds to them rather than replacing them", ctx do
    extra = Path.join(ctx.tmp_dir, "extra.txt")
    Polianka.Config.put_test(:access_masks, [extra])
    names = Masks.names()
    for d <- Masks.default(), do: assert(d in names)
    assert extra in names
  end

  test "the user's cookie and a group home's cookie are masked; a missing cookie is not", ctx do
    missing = Path.join(ctx.tmp_dir, "nohome")
    got = Masks.resolve(home: ctx.home, homes: [ctx.group, missing])
    assert Path.join(ctx.home, ".erlang.cookie") in got
    assert Path.join(ctx.group, ".erlang.cookie") in got
    refute Path.join(missing, ".erlang.cookie") in got
  end

  test "a symlink into a mask is the mask too", ctx do
    link = Path.join(ctx.tmp_dir, "cookie-link")
    File.ln_s!(Path.join(ctx.home, ".erlang.cookie"), link)
    Polianka.Config.put_test(:access_masks, [link])
    got = Masks.resolve(home: ctx.home, homes: [])
    assert link in got
    assert Path.join(ctx.home, ".erlang.cookie") in got
  end

  test "an extra mask passed as an option is resolved only when it exists", ctx do
    secret = Path.join(ctx.home, "secret")
    File.write!(secret, "s")
    got = Masks.resolve(home: ctx.home, homes: [], masks: [secret, secret <> ".absent"])
    assert secret in got
    refute (secret <> ".absent") in got
  end

  test "a host command runs with /dev/null bound over each mask, and a lifted run has none", ctx do
    secret = Path.join(ctx.tmp_dir, "control.sock")
    File.write!(secret, "")
    Polianka.Config.put_test(:access_masks, [secret])
    rec = %{"class" => "jobs", "cwd" => ctx.tmp_dir, "paths" => [], "argv" => ["cat", secret]}

    assert binds_null?(Confine.bwrap_argv(rec), secret)
    refute binds_null?(Confine.bwrap_argv(Map.put(rec, "lift_masks", true)), secret)
  end

  defp binds_null?(argv, path),
    do: argv |> Enum.chunk_every(3, 1, :discard) |> Enum.any?(&(&1 == ["--ro-bind", "/dev/null", path]))
end
