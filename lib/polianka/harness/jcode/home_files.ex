defmodule Polianka.Harness.Jcode.HomeFiles do
  @moduledoc """
  The files jcode keeps in a session's home (`Polianka.Harness.Home`): the short run dir its sockets live in, the
  login, config and MCP server seeding from the manager's home, and the reasoning effort pinned in `config.toml`.
  """
  alias Polianka.Fs
  alias Polianka.Persist.Raw

  @doc "The short run dir of a home (unix socket paths are length-limited)."
  def home_layout(home),
    do:
      Path.join([
        System.tmp_dir!(),
        "pe-edge",
        :crypto.hash(:sha256, home) |> Base.encode16(case: :lower) |> binary_part(0, 12)
      ])

  @doc "Link or copy the login and config files of `from` into `to` (never overwriting what `to` has)."
  def seed_home(from, to) do
    for n <- ["auth.json", "openai-auth.json", "config.toml", "mcp.json"] do
      src = Path.join(from, n)
      dst = Path.join(to, n)

      cond do
        Fs.exists?(dst) or match?({:ok, _}, Fs.read_link(dst)) ->
          :ok

        match?({:ok, _}, Fs.read_link(src)) ->
          {:ok, target} = Fs.read_link(src)
          Raw.symlink(:env, Path.expand(target, from), dst)

        n == "config.toml" and Fs.regular?(src) ->
          Raw.copy(:env, src, dst)

        Fs.regular?(src) ->
          Raw.symlink(:env, src, dst)

        true ->
          :ok
      end
    end

    :ok
  end

  # a child's config.toml is a copy of the manager's, and jcode starts on its frozen `anthropic_reasoning_effort`
  # (often low) until the planned effort arrives: the copy takes the planned one. A symlink is replaced by a copy,
  # the manager's file is never written, and a config without an effort line is copied as it is.
  @doc "Pin the reasoning effort of the home's config.toml to `level` (nil: leave it)."
  def pin_effort(_home, nil), do: :ok

  def pin_effort(home, level) do
    path = Path.join(home, "config.toml")

    with {:ok, bin} <- Fs.read(path),
         true <- Regex.match?(~r/^\s*anthropic_reasoning_effort\s*=/m, bin),
         new = Regex.replace(~r/^(\s*anthropic_reasoning_effort\s*=\s*)"[^"]*"/m, bin, "\\1\"#{level}\""),
         true <- new != bin do
      if match?({:ok, _}, File.read_link(path)), do: File.rm!(path)
      Raw.write!(:external, path, new)
    end

    :ok
  end
end
