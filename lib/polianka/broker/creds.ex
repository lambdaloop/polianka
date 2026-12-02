defmodule Polianka.Broker.Creds do
  @moduledoc """
  Credentials never belong in a stored grant pattern or on a card. `strip/1` turns `https://git:TOKEN@host/id`
  into `https://host/id` and drops `?token=`/`?access_token=` style parameters; `redact_argv/1` also hides
  `Authorization:` headers and the value of `--token`/`-u` style options (card text only, the run keeps
  the real argv). `canon_remote/1` is the form two spellings of one git remote are compared in (scheme,
  user, `.git` and a trailing slash do not count).
  """

  @secret_params ~w(access_token token private_token auth_token api_key apikey password passwd secret sig signature
                    x-amz-signature x-amz-credential x-amz-security-token)
  @param_re Regex.compile!("([?&])(?:" <> Enum.join(@secret_params, "|") <> ")=[^&\\s#'\"]*", "i")

  @web_schemes ~w(http https ftp)

  @doc "A string with URL credentials removed (userinfo with a secret, secret query parameters)."
  def strip(s) when is_binary(s) do
    s
    |> then(
      &Regex.replace(~r{([A-Za-z][A-Za-z0-9+.-]*)://([^/\s@]*)@}, &1, fn full, scheme, userinfo ->
        if secret_userinfo?(scheme, userinfo), do: scheme <> "://", else: full
      end)
    )
    |> strip_params()
  end

  def strip(other), do: other

  # `ssh://git@host` names a user, not a secret; any userinfo of a web url, or a `user:secret`, is stripped
  defp secret_userinfo?(scheme, userinfo),
    do: String.downcase(scheme) in @web_schemes or String.contains?(userinfo, ":")

  defp strip_params(s) do
    s
    |> then(&Regex.replace(@param_re, &1, "\\1"))
    |> then(&Regex.replace(~r/\?&+/, &1, "?"))
    |> then(&Regex.replace(~r/&{2,}/, &1, "&"))
    |> then(&Regex.replace(~r/[?&](?=$|[\s#'"])/, &1, ""))
  end

  @secret_flags ~w(--token --password --passwd --api-key --access-token --auth-token --bearer --secret -u --user
                   --oauth2-bearer --proxy-user -U)
  @auth_header ~r/\A\s*(authorization|proxy-authorization|x-api-key|x-auth-token|private-token)\s*:/i

  @doc "An argv for display: URL credentials stripped, header and option secrets hidden."
  def redact_argv(argv) when is_list(argv), do: redact(argv, [])
  def redact_argv(other), do: other

  defp redact([], acc), do: Enum.reverse(acc)

  defp redact([flag, _value | rest], acc) when flag in @secret_flags,
    do: redact(rest, ["<redacted>", flag | acc])

  defp redact([a | rest], acc) when is_binary(a) do
    cond do
      Regex.match?(@auth_header, a) ->
        [name | _] = String.split(a, ":", parts: 2)
        redact(rest, [String.trim(name) <> ": <redacted>" | acc])

      m = Regex.run(~r/\A(--[a-z-]+)=/, a) ->
        if Enum.at(m, 1) in @secret_flags,
          do: redact(rest, [Enum.at(m, 1) <> "=<redacted>" | acc]),
          else: redact(rest, [strip(a) | acc])

      true ->
        redact(rest, [strip(a) | acc])
    end
  end

  defp redact([a | rest], acc), do: redact(rest, [a | acc])

  @doc """
  One git remote spelling reduced to `host/path` (lowercase host, no user, scheme, `.git` or trailing slash).
  `https://git:T@git.overleaf.com/ID`, `https://git.overleaf.com/ID/` and `git@github.com:o/r.git` match
  `git.overleaf.com/ID` and `github.com/o/r`. A path or any other string is returned unchanged.
  """
  def canon_remote(s) when is_binary(s) do
    s = strip(s)

    cond do
      m = Regex.run(~r{\A(?:https?|ssh|git)://(?:[^/@\s]*@)?([^/\s]+)/?(.*)\z}i, s) ->
        join(Enum.at(m, 1), Enum.at(m, 2))

      m = Regex.run(~r{\A(?:[^@/:\s]+@)?([A-Za-z0-9][A-Za-z0-9.*-]*):(?!//)/?(.*)\z}, s) ->
        join(Enum.at(m, 1), Enum.at(m, 2))

      true ->
        s
    end
  end

  def canon_remote(other), do: other

  defp join(host, path) do
    path = path |> String.trim("/") |> String.replace_suffix(".git", "") |> String.trim("/")
    host = String.downcase(host)
    if path == "", do: host, else: host <> "/" <> path
  end
end
