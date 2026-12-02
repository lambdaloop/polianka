defmodule Polianka.Sandbox.Standard do
  @moduledoc """
  The one standard writable set of a sandboxed session beyond its own grants: the toolchain homes that
  `cargo`, `rustup`, `uv`, `pip`, `pixi`, and Hugging Face downloads write to. It is the config key
  `sandbox_extra_rw` (documented in `docs/config.md`, see `docs/access.md`): the schema default is the list
  below, a set value replaces it, `[]` turns it off.

  `~` is the session's user home. Only absolute paths count, and a dir that does not exist is skipped (a
  session never litters the home with toolchain dirs the user does not use, and `polianka-exec` refuses a
  missing `--rw`).

  Writable does not mean every file in it: `protected/1` lists the credential and hook-like files inside
  the standard dirs (`~/.cargo/credentials*`, `~/.cargo/config*`, Hugging Face tokens). They stay readable
  and become read-only overlays on top of the writable bind.

  Never in the set, and never made writable by it: `~/.ssh`, `~/.gnupg`, `~/.config/gh`, `~/.netrc`,
  `~/.git-credentials` (masked, `Polianka.Sandbox.CredMasks`), `~/.jcode` (the session writes its own jcode
  home, a private dir under its run dir), the hub data dir and `~/.erlang.cookie`.
  """

  @doc "The documented default of `sandbox_extra_rw`, with `~` unexpanded."
  def defaults, do: ~w(~/.cargo ~/.rustup ~/.cache ~/.local/share/uv ~/.pixi)

  @protected ~w(
    .cargo/credentials .cargo/credentials.toml .cargo/config .cargo/config.toml
    .cache/huggingface/token .cache/huggingface/stored_tokens
  )

  @doc """
  The writable paths of the standard set for `user_home`: the config value, `~` expanded, absolute only,
  existing dirs only.
  """
  def writable(user_home) do
    for p <- List.wrap(Polianka.Config.get(:sandbox_extra_rw)),
        is_binary(p),
        p != "",
        e = expand(p, user_home),
        String.starts_with?(e, "/"),
        File.dir?(e),
        uniq: true,
        do: e
  end

  @doc "Files inside the standard dirs that stay read-only: credentials and tool config (existing files only)."
  def protected(user_home) do
    dirs = writable(user_home)

    for rel <- @protected,
        f = Path.join(user_home, rel),
        File.exists?(f),
        Enum.any?(dirs, &(f == &1 or String.starts_with?(f, &1 <> "/"))),
        do: f
  end

  defp expand("~", home), do: home
  defp expand("~/" <> rest, home), do: Path.expand(rest, home)
  defp expand(p, _home), do: if(String.starts_with?(p, "/"), do: Path.expand(p), else: nil)
end
