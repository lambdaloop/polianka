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
  @builtins ~w(cd export set unset source eval exit alias unalias read ulimit umask trap wait type command hash return shift : .)

  # `env VAR=value` and `VAR=value cmd` are dropped only for names that change nothing the grant judges
  # (never GIT_*, SSH_*, LD_*, PATH, HOME, *_PROXY, GH_HOST, HF_ENDPOINT, ...: they run commands or redirect)
  @safe_env ~r/\A(LC_[A-Z_]+|LANG|LANGUAGE|TZ|TERM|NO_COLOR|CI|PYTHONUNBUFFERED|CUDA_VISIBLE_DEVICES|OMP_NUM_THREADS|MKL_NUM_THREADS|GIT_TERMINAL_PROMPT|GH_PROMPT_DISABLED|GH_NO_UPDATE_NOTIFIER|HF_HUB_ENABLE_HF_TRANSFER|HF_HUB_DISABLE_PROGRESS_BARS|TQDM_DISABLE|DEBIAN_FRONTEND)\z/

  @doc "True for `NAME=value` where dropping the assignment changes nothing a grant judges."
  def safe_assignment?(word) do
    case String.split(word, "=", parts: 2) do
      [name, _] -> Regex.match?(@safe_env, name)
      _ -> false
    end
  end

  @doc """
  A plain `sh -c "<one command>"` stands for that command's words: `["sh", "-c", "scp a h:/x"]` is
  `["scp", "a", "h:/x"]`, so it is judged, granted and run as the bare argv. So are `env [VAR=value]... cmd`,
  `nohup cmd`, `time [-p] cmd` and `exec cmd` (and any nesting of them), the assignments only when they are
  harmless (`safe_assignment?/1`). A wrapper that needs a shell (chaining, expansion, globs, a builtin,
  another `VAR=value`) is returned unchanged and matches no grant.
  """
  def unwrap(argv), do: unwrap(argv, 6)

  defp unwrap(argv, 0), do: argv

  defp unwrap(argv, n) do
    case step(argv) do
      ^argv -> argv
      next -> unwrap(next, n - 1)
    end
  end

  defp step([sh, "-c", cmd] = argv) do
    with true <- RemoteCommand.prog_name(sh) in @shells,
         {:ok, words} <- RemoteCommand.plain_words(cmd),
         {:ok, [first | _] = rest} <- drop_assignments(words),
         false <- first in @builtins do
      rest
    else
      _ -> argv
    end
  end

  defp step([c | rest] = argv) when is_binary(c) do
    case {RemoteCommand.prog_name(c), rest} do
      {"env", _} -> env_step(argv, rest)
      {"nohup", [w | _]} -> if String.starts_with?(w, "-"), do: argv, else: rest
      {"exec", [w | _]} -> if String.starts_with?(w, "-"), do: argv, else: rest
      {"time", ["-p", w | _] = r} -> if String.starts_with?(w, "-"), do: argv, else: tl(r)
      {"time", [w | _]} -> if String.starts_with?(w, "-"), do: argv, else: rest
      _ -> argv
    end
  end

  defp step(argv), do: argv

  defp env_step(argv, rest) do
    rest = if match?(["--" | _], rest), do: tl(rest), else: rest

    case drop_assignments(rest) do
      {:ok, [w | _] = cmd} -> if String.starts_with?(w, "-"), do: argv, else: cmd
      _ -> argv
    end
  end

  # leading `NAME=value` words: all harmless and a command after them, else :error
  defp drop_assignments(words) do
    {assigns, cmd} = Enum.split_while(words, &Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*=/, &1))

    if cmd != [] and Enum.all?(assigns, &safe_assignment?/1), do: {:ok, cmd}, else: :error
  end

  @doc "True for `git [-C dir | -c k=v | --flag]... push ...`."
  def git_push?([c | rest]), do: RemoteCommand.prog_name(c) == "git" and git_sub(rest) == "push"
  def git_push?(_), do: false

  @git_read ~w(fetch ls-remote clone)
  @git_read_bad ~w(config template upload-pack receive-pack exec config-env)

  @doc "True for a `git fetch|ls-remote|clone` that carries nothing that runs a command (it only reads the remote)."
  def git_read?([c | rest] = argv) do
    RemoteCommand.prog_name(c) == "git" and git_sub(rest) in @git_read and push_safe?(argv) and
      not Enum.any?(argv, fn
        "--" <> name -> name |> String.split("=") |> hd() |> long_bad?(@git_read_bad)
        _ -> false
      end)
  end

  def git_read?(_), do: false

  @hf ~w(hf huggingface-cli)

  @doc """
  True when the argv (after `unwrap/1`) only reads from its remote and so needs no grant: `git fetch`,
  `ls-remote`, `clone`, `gh` views, lists and GET api calls, `hf download`.
  """
  def read_only?(argv0) when is_list(argv0) do
    argv = unwrap(argv0)

    case argv do
      [c, "download" | _] -> RemoteCommand.prog_name(c) in @hf
      [c | _] -> git_read?(argv) or (RemoteCommand.prog_name(c) == "gh" and Polianka.Broker.Gh.read?(argv))
      _ -> false
    end
  end

  def read_only?(_), do: false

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
        String.downcase(Enum.at(m, 1)) <> "://" <> (Enum.at(m, 2) |> String.split("@") |> List.last())

      m = Regex.run(~r{^(?:[^@/:\s]+@)?([A-Za-z0-9][A-Za-z0-9.-]*):(?!//)}, a) ->
        Enum.at(m, 1)

      true ->
        nil
    end
  end
end
