defmodule Polianka.Sandbox.Standard do
  @moduledoc """
  The one standard writable set of a sandboxed session beyond its own grants: the download caches of
  `cargo`, `uv`, `pip`, `pixi` and Hugging Face. It is the config key `sandbox_extra_rw` (documented in
  `docs/config.md`, see `docs/access.md`): the schema default is the list below, a set value replaces it,
  `[]` turns it off.

  Cache subfolders only, never a tool home: `~/.cargo` (so `~/.cargo/bin` and `~/.cargo/config*`),
  `~/.rustup`, `~/.pixi` (its bin and shared envs), `~/.local/share/uv` (python installs) and the rest of
  `~/.cache` stay read-only. A session must not replace a binary or a hook that Lili runs outside the sandbox.

  `~` is the session's user home. Only absolute paths count, and a dir that does not exist is skipped (a
  session never litters the home with cache dirs the user does not use, and `polianka-exec` refuses a
  missing `--rw`).

  Writable does not mean every file in it: `protected/1` lists the credential and hook-like files that sit
  inside a writable dir (`~/.cargo/credentials*`, `~/.cargo/config*`, Hugging Face tokens). They stay
  readable and become read-only overlays on top of the writable bind, whether or not they exist;
  `placeholders/1` creates the missing ones (empty) so the overlay can bind.

  Never in the set, and never made writable by it: `~/.ssh`, `~/.gnupg`, `~/.config/gh`, `~/.netrc`,
  `~/.git-credentials` (masked, `Polianka.Sandbox.CredMasks`), `~/.jcode` (the session writes its own jcode
  home, a private dir under its run dir), the hub data dir and `~/.erlang.cookie`.
  """

  alias Polianka.Persist.Raw

  @defaults ~w(
    ~/.cargo/registry ~/.cargo/git ~/.cache/uv ~/.cache/pip ~/.cache/huggingface/hub ~/.cache/rattler
  )

  @doc "The documented default of `sandbox_extra_rw`, with `~` unexpanded."
  def defaults, do: @defaults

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

  @doc """
  Files inside the standard dirs that stay read-only: credentials and tool config. Existence does not
  matter: an absent file in a writable dir is still overlaid (see `placeholders/1`), so a session cannot
  create `~/.cargo/config.toml` in a dir it may write.
  """
  def protected(user_home) do
    dirs = writable(user_home)

    for rel <- @protected,
        f = Path.join(user_home, rel),
        Enum.any?(dirs, &(f == &1 or String.starts_with?(f, &1 <> "/"))),
        do: f
  end

  @doc """
  Creates the empty file for each `protected/1` path that is missing, with its parent dirs, so the
  overlay has a target to bind. Returns the paths it created.
  """
  def placeholders(user_home) do
    for f <- protected(user_home),
        not File.exists?(f),
        File.mkdir_p(Path.dirname(f)) == :ok,
        Raw.write(:env, f, "") == :ok,
        do: f
  end

  defp expand("~", home), do: home
  defp expand("~/" <> rest, home), do: Path.expand(rest, home)
  defp expand(p, _home), do: if(String.starts_with?(p, "/"), do: Path.expand(p), else: nil)
end
