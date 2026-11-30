defmodule Polianka.Broker.GrantArgs do
  @moduledoc """
  A standing publish or upload grant names a destination, not a way of reaching it. These checks refuse
  to match a grant (so the request asks again) when the argv carries an option that runs a command, reads
  a config file or sends to more than one destination:

    * `git push`: `-c <key>=<value>` for a key that names a command or a transport, `--receive-pack`,
      `--exec`, `--upload-pack`, and an `ext::` remote
    * upload tools: ssh `-o ProxyCommand=...`/`LocalCommand`, `-S`, `-F`, rsync `-e`/`--rsh`/`--rsync-path`/
      `-M`, curl `-K`/`--config`, and more than one distinct remote host
  """

  alias Polianka.Broker.RemoteCommand

  # git config keys that run a program or choose a transport helper
  @cfg_bad ~r/ssh|proxy|pack|command|exec|helper|hook|ext|editor|pager|askpass|fsmonitor|alias|url\.|include/i
  @push_long ~w(receive-pack exec upload-pack config-env)

  @upload_tools ~w(scp rsync sftp curl rclone aws gsutil gcloud hf huggingface-cli)
  @doc "True when the argv runs a known transfer tool."
  def upload_tool?([c | _]), do: RemoteCommand.prog_name(c) in @upload_tools
  def upload_tool?(_), do: false

  # shells whose `-c` string may wrap one plain command, and shell words that run no program
  @shells ~w(sh bash dash)
  @builtins ~w(cd export set unset source eval exec exit alias unalias read ulimit umask trap wait type command hash return shift : .)

  @doc """
  A plain `sh -c "<one command>"` stands for that command's words: `["sh", "-c", "scp a h:/x"]` is
  `["scp", "a", "h:/x"]`, so it is judged, granted and run as the bare argv. A wrapper that needs a shell
  (chaining, expansion, globs, a builtin, a leading `VAR=value`) is returned unchanged and matches no grant.
  """
  def unwrap([sh, "-c", cmd] = argv) do
    with true <- RemoteCommand.prog_name(sh) in @shells,
         {:ok, [first | _] = words} <- RemoteCommand.plain_words(cmd),
         false <- first in @builtins or String.contains?(first, "=") do
      words
    else
      _ -> argv
    end
  end

  def unwrap(argv), do: argv

  @doc "True for `git [-C dir | -c k=v | --flag]... push ...`."
  def git_push?([c | rest]), do: RemoteCommand.prog_name(c) == "git" and git_sub(rest) == "push"
  def git_push?(_), do: false

  defp git_sub([f, _ | rest]) when f in ["-C", "-c", "--git-dir", "--work-tree"], do: git_sub(rest)
  defp git_sub(["-" <> _ | rest]), do: git_sub(rest)
  defp git_sub([s | _]), do: s
  defp git_sub([]), do: nil

  @doc "True when a `git push` argv carries nothing that runs a command."
  def push_safe?(argv) when is_list(argv), do: not Enum.any?(pairs(argv), &push_bad?/1)
  def push_safe?(_), do: false

  # [{arg, next}] so an option that takes its value as the next word can be judged with it
  defp pairs(argv), do: Enum.zip(argv, tl(argv) ++ [nil])

  defp push_bad?({"-c", v}), do: cfg_bad?(v)
  defp push_bad?({"-c" <> v, _}) when v != "", do: cfg_bad?(v)
  defp push_bad?({"--" <> name, _}), do: name |> String.split("=") |> hd() |> long_bad?(@push_long)
  defp push_bad?({"ext::" <> _, _}), do: true
  defp push_bad?({a, _}), do: String.starts_with?(a, "ext::")

  defp cfg_bad?(v), do: is_binary(v) and Regex.match?(@cfg_bad, v)

  # git takes any unique prefix of a long option
  defp long_bad?("", _), do: false
  defp long_bad?(name, banned), do: Enum.any?(banned, &String.starts_with?(&1, name))

  @ssh_o_bad ~r/command|proxy|include|config|ssh|program|pkcs11|provider/i

  @doc "True when an upload argv carries nothing that runs a command and names one destination host."
  def upload_safe?(argv) when is_list(argv) do
    prog = argv |> hd() |> RemoteCommand.prog_name()

    not Enum.any?(pairs(argv), &upload_bad?(prog, &1)) and one_host?(argv)
  end

  def upload_safe?(_), do: false

  # ssh-family tools: -o with a command-running option, -S program, -F config
  defp upload_bad?(p, {"-o", v}) when p in ~w(scp sftp rsync), do: ssh_o_bad?(v)
  defp upload_bad?(p, {"-o" <> v, _}) when p in ~w(scp sftp) and v != "", do: ssh_o_bad?(v)

  defp upload_bad?(p, {"-" <> f, v}) when p in ~w(scp sftp) and f != "" do
    Regex.match?(~r/^[A-Za-z]*[SFJ]$/, f) or (Regex.match?(~r/^[A-Za-z]+o$/, f) and ssh_o_bad?(v))
  end

  defp upload_bad?("rsync", {"--" <> n, _}), do: long_bad?(opt_name(n), ~w(rsh rsync-path remote-option))
  defp upload_bad?("rsync", {"-" <> f, _}), do: Regex.match?(~r/^[A-Za-z]*[eM]/, f)
  defp upload_bad?("curl", {"--" <> n, _}), do: long_bad?(opt_name(n), ~w(config next))
  defp upload_bad?("curl", {"-" <> f, _}), do: Regex.match?(~r/^[A-Za-z]*K/, f)
  defp upload_bad?("rclone", {"--" <> n, _}), do: long_bad?(opt_name(n), ~w(sftp-ssh config))
  defp upload_bad?("rclone", {a, _}), do: Regex.match?(~r/:sftp[,:]|ssh\s*=|^:/i, a)
  defp upload_bad?("gsutil", {"-o", _}), do: true
  defp upload_bad?("gsutil", {"-" <> f, _}), do: Regex.match?(~r/^[A-Za-z]*o/, f)
  defp upload_bad?(_, _), do: false

  defp opt_name(n), do: n |> String.split("=") |> hd()

  defp ssh_o_bad?(v), do: is_binary(v) and Regex.match?(@ssh_o_bad, v)

  # `curl -T f https://granted https://other` sends to both: every remote host named must be the one
  defp one_host?(argv) do
    hosts =
      argv
      |> Enum.drop(1)
      |> Enum.reject(&String.starts_with?(&1, "-"))
      |> Enum.map(&host_of/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    length(hosts) <= 1
  end

  defp host_of(a) do
    cond do
      m = Regex.run(~r{^([a-z][a-z0-9+.-]*)://([^/\s]+)}i, a) ->
        String.downcase(Enum.at(m, 1)) <> "://" <> Enum.at(m, 2)

      m = Regex.run(~r{^(?:[^@/:\s]+@)?([A-Za-z0-9][A-Za-z0-9.-]*):(?!//)}, a) ->
        Enum.at(m, 1)

      true ->
        nil
    end
  end
end
