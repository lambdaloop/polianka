defmodule Polianka.Harness.Jcode.HomeFiles do
  @moduledoc """
  The files jcode keeps in a session's home (`Polianka.Harness.Home`): the short run dir its sockets live in, the
  login, config and MCP server seeding from the manager's home, the reasoning effort pinned in `config.toml`, and the
  user's own provider profiles (`[providers.<name>]`) kept in step with `~/.jcode/config.toml`.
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

  # a home's config.toml is a copy made once (the manager's, often weeks old): a provider profile Lili adds to her own
  # ~/.jcode/config.toml (a local openai-compatible server, say) never reached the session, so its models were missing
  # from the hub picker and set_model refused them. At every launch the copy's `[providers.*]` tables are replaced by
  # the user's, and everything else in the copy (effort, default model) stays as it is.
  @doc "Replace the `[providers.*]` tables of the home's config.toml with those of `user_home`'s (no file: leave it)."
  def follow_providers(home, user_home) do
    src = Path.join(user_home, "config.toml")
    dst = Path.join(home, "config.toml")

    with false <- Path.expand(src) == Path.expand(dst),
         false <- match?({:ok, _}, File.read_link(dst)),
         {:ok, mine} <- Fs.read(dst),
         {:ok, user} <- Fs.read(src),
         new = with_providers(mine, user),
         true <- new != mine do
      Raw.write!(:external, dst, new)
    end

    :ok
  end

  @doc false
  def with_providers(mine, user) do
    {ours, rest} = split_providers(mine)
    {theirs, _} = split_providers(user)
    rest = rest |> Enum.join("\n") |> String.trim_trailing()

    cond do
      theirs == ours -> mine
      theirs == [] -> rest <> "\n"
      true -> rest <> "\n\n" <> (theirs |> Enum.join("\n") |> String.trim()) <> "\n"
    end
  end

  # {provider table lines, other lines}: a table runs from its `[header]` or `[[header]]` to the next header
  defp split_providers(bin) do
    {prov, rest, _in?} =
      bin
      |> String.split(~r/\r?\n/)
      |> Enum.reduce({[], [], false}, fn line, {p, r, inside} ->
        inside =
          case Regex.run(~r/^\s*\[\[?\s*([^\]\s]+)\s*\]\]?\s*(#.*)?$/, line) do
            [_, name | _] -> name == "providers" or String.starts_with?(name, "providers.")
            _ -> inside
          end

        if inside, do: {[line | p], r, inside}, else: {p, [line | r], inside}
      end)

    {Enum.reverse(prov), Enum.reverse(rest)}
  end
end
