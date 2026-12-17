defmodule Polianka.Config do
  @moduledoc """
  Read tunables through `get/2`; never `Application.get_env(:polianka, ...)` outside this module.

  Resolution, first hit wins:

    1. a process-local test override (`put_test/2`, visible to the process and its `$callers`)
    2. a topic override (`get(key, topic: t)` only, keys whose scopes include `:topic`): a `config.set` event on the
       topic folded into its projection (`set/3`, `Polianka.Projection.config/1`)
    3. project file `<cwd>/.polianka.toml`
    4. user file `~/.config/polianka/config.toml` (`write_user/2` is the only writer, used by /settings)
    5. install file `<hub data dir>/config.toml` (`Polianka.Paths.install_config_file/1`): settings an install
       keeps with its data, written by `scripts/install.sh` or `bin/polianka-migrate config-install`
    6. app env (`config/*.exs`, `runtime.exs`, `Application.put_env` in tests)
    7. the default declared in `Polianka.Config.Schema`

  The files are TOML (`Polianka.Config.Toml`) with flat `key = value` lines. A file is validated whole
  against the schema (known key, `:user` scope, type, bounds): one bad line rejects the file, the last good
  layer stays, the errors are kept in `errors/0` and a `config.invalid` event is appended to the `_config`
  topic when the store is up. `Polianka.Config.Loader` reloads on a changed mtime (5 s poll, which also works
  on network file systems).

  Layer 6 is the only place that reads the app env; every other module goes through here.
  """
  alias Polianka.Config.{Schema, Toml}
  alias Polianka.Config.Schema.Key
  alias Polianka.EventStore.Fsync

  @layers [:project, :user, :install]
  # keys renamed in a release: an old name in a file is ignored (never an error that rejects the whole layer) and
  # `rename_install_keys/0` rewrites it in the install file at hub boot
  @renamed %{"human_name" => "user_display_name"}
  @topic "_config"

  @doc "Effective value of `key`. `scope` is `:global` (default) or `topic: t`, which also sees the topic's overrides."
  @spec get(atom, :global | keyword) :: term
  def get(key, scope \\ :global) when is_atom(key) do
    {value, _layer} = lookup(key, scope)
    value
  end

  @doc "The layer that decides `key`: `:test`, `:topic`, `:project`, `:user`, `:install`, `:app_env` or `:default`."
  @spec source(atom, :global | keyword) :: atom
  def source(key, scope \\ :global), do: lookup(key, scope) |> elem(1)

  @doc "One field (`:main_branch`, `:land_check`, `:env_links`) of the `:repos` entry for `repo` (string keys in files), or nil."
  @spec repo(Path.t(), atom) :: term
  def repo(repo, field) when is_atom(field) do
    entry = Map.get(get(:repos), to_string(repo)) || %{}
    Map.get(entry, to_string(field)) || Map.get(entry, field)
  end

  @doc "Options map stored under a module name in the app env (`config :polianka, Some.Module, opts`)."
  @spec module_opts(module) :: keyword
  def module_opts(mod) when is_atom(mod), do: Application.get_env(:polianka, mod) || []

  @doc "Replace the options stored under a module name in the app env (an endpoint's config, read by Phoenix at its start)."
  @spec put_module_opts(module, keyword) :: :ok
  def put_module_opts(mod, opts) when is_atom(mod) and is_list(opts), do: Application.put_env(:polianka, mod, opts)

  @doc "Set a `:global` key in the running node's app env (live operations such as `polianka-migrate node-setup`). Not persisted: a restart reads the config again."
  @spec put_runtime(atom, term) :: :ok
  def put_runtime(key, value) when is_atom(key) do
    schema!(key)
    Application.put_env(:polianka, key, value)
  end

  @doc "Process-local override for tests, seen by this process, its `$callers` and its `$ancestors` (so
  `start_supervised` children and linked servers see it). Erased when the ExUnit test ends. Returns `:ok`."
  @spec put_test(atom, term) :: :ok
  def put_test(key, value) when is_atom(key) do
    schema!(key)
    pk = {__MODULE__, :test, self(), key}
    if :persistent_term.get(pk, :none) == :none, do: erase_on_exit(pk)
    :persistent_term.put(pk, {value})

    if not :persistent_term.get({__MODULE__, :test_overrides}, false),
      do: :persistent_term.put({__MODULE__, :test_overrides}, true)

    :ok
  end

  @doc "Remove a `put_test/2` override."
  @spec delete_test(atom) :: :ok
  def delete_test(key) do
    :persistent_term.erase({__MODULE__, :test, self(), key})
    :ok
  end

  # inside an ExUnit test (or setup) the override is erased when the test ends; elsewhere it stays until delete_test/1.
  # The hook is `test/test_helper.exs`'s (it registers `on_exit`); with none set (production) there is nothing to do.
  defp erase_on_exit(pk) do
    case :persistent_term.get({__MODULE__, :test_on_exit}, nil) do
      hook when is_function(hook, 1) -> hook.(pk)
      _ -> :ok
    end
  catch
    :error, %ArgumentError{} -> :ok
  end

  defp lookup(key, scope) do
    k = schema!(key)

    with :error <- test_override(key),
         :error <- topic_value(key, k, scope),
         :error <- layer_value(key),
         :error <- app_env(key) do
      {default(k), :default}
    end
  end

  defp schema!(key) do
    Schema.get(key) || raise ArgumentError, "unknown config key #{inspect(key)}: declare it in Polianka.Config.Schema"
  end

  defp default(%Key{default: f}) when is_function(f, 0), do: f.()
  defp default(%Key{default: d}), do: d

  # no override was ever set in this VM (always so in production): skip the override walk
  defp test_override(key) do
    if :persistent_term.get({__MODULE__, :test_overrides}, false), do: test_override_walk(key), else: :error
  end

  defp test_override_walk(key) do
    pids = [self() | Process.get(:"$callers", [])] ++ Process.get(:"$ancestors", [])

    Enum.find_value(pids, :error, fn pid ->
      case pid_get(pid, key) do
        {v} -> {v, :test}
        _ -> nil
      end
    end)
  end

  # persistent_term, not Process.info/2: asking another process for its dictionary changed LiveView test timing
  defp pid_get(pid, key) do
    case :persistent_term.get({__MODULE__, :test, pid, key}, :none) do
      {v} -> {v}
      :none -> nil
    end
  end

  defp topic_value(key, %Key{scopes: scopes}, topic: t) when is_binary(t) do
    with true <- :topic in scopes,
         {:ok, v} <- :persistent_term.get({__MODULE__, :topic, t}, %{}) |> Map.fetch(key) do
      {v, :topic}
    else
      _ -> :error
    end
  end

  defp topic_value(_key, _k, _scope), do: :error

  defp layer_value(key) do
    layers = :persistent_term.get({__MODULE__, :layers}, %{})

    Enum.find_value(@layers, :error, fn l ->
      case layers |> Map.get(l, %{}) |> Map.fetch(key) do
        {:ok, v} -> {v, l}
        :error -> nil
      end
    end)
  end

  defp app_env(key) do
    case Application.fetch_env(:polianka, key) do
      {:ok, v} -> {v, :app_env}
      :error -> :error
    end
  end

  # ---- files ----

  @doc "Paths of the layer files, `[project: path | nil, user: path | nil, install: path | nil]`."
  def files do
    [
      project: Application.get_env(:polianka, :config_project_file, Path.expand(".polianka.toml")),
      user: Application.get_env(:polianka, :config_user_file, Path.expand("~/.config/polianka/config.toml")),
      install: install_file()
    ]
  end

  defp install_file do
    case Application.fetch_env(:polianka, :config_install_file) do
      {:ok, path} -> path
      :error -> Polianka.Paths.install_config_file()
    end
  end

  @doc """
  Read and validate every layer file. A layer that fails is rejected whole and its last good map stays.
  A missing file is an empty layer. Returns `:ok` or `{:error, %{layer => [message]}}`.
  """
  @spec reload(keyword) :: :ok | {:error, map}
  def reload(files \\ files()) do
    old = :persistent_term.get({__MODULE__, :layers}, %{})

    {layers, errors} =
      Enum.reduce(files, {old, %{}}, fn {layer, path}, {acc, errs} ->
        case path |> load_file() |> machine_only(layer) do
          {:ok, map} -> {Map.put(acc, layer, map), errs}
          {:error, msgs} -> {acc, Map.put(errs, layer, msgs)}
        end
      end)

    :persistent_term.put({__MODULE__, :layers}, layers)
    :persistent_term.put({__MODULE__, :errors}, errors)
    if errors != %{}, do: report(errors)
    if errors == %{}, do: :ok, else: {:error, errors}
  end

  @doc "Messages of the layers that failed their last load (`%{}` when all good)."
  def errors, do: :persistent_term.get({__MODULE__, :errors}, %{})

  @doc "Validated `%{atom => value}` of one layer."
  def layer(name), do: :persistent_term.get({__MODULE__, :layers}, %{}) |> Map.get(name, %{})

  # settings that change what runs on the machine (the job scheduler) never come from a repo's project file
  @machine_only [:job_scheduler]

  defp machine_only({:ok, map}, :project) do
    case Enum.filter(@machine_only, &Map.has_key?(map, &1)) do
      [] -> {:ok, map}
      keys -> {:error, Enum.map(keys, &"#{&1}: not settable in the project file")}
    end
  end

  defp machine_only(result, _layer), do: result

  defp load_file(nil), do: {:ok, %{}}

  defp load_file(path) do
    case File.read(path) do
      {:ok, text} ->
        with {:ok, raw} <- toml(text, path), do: validate(raw)

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error, ["#{path}: #{:file.format_error(reason)}"]}
    end
  end

  defp toml(text, path) do
    case Toml.parse(text) do
      {:ok, raw} -> {:ok, raw}
      {:error, msg} -> {:error, ["#{path}: #{msg}"]}
    end
  end

  @doc "Validate a raw `%{\"key\" => value}` layer. `{:ok, %{atom => value}}` or `{:error, [message]}`."
  @spec validate(map) :: {:ok, map} | {:error, [String.t()]}
  def validate(raw) do
    {ok, errs} =
      raw
      |> Map.drop(Map.keys(@renamed))
      |> Enum.reduce({%{}, []}, fn {name, v}, {ok, errs} ->
        case check(name, v, [:global, :user]) do
          {:ok, key} -> {Map.put(ok, key, v), errs}
          {:error, msg} -> {ok, [msg | errs]}
        end
      end)

    if errs == [], do: {:ok, ok}, else: {:error, Enum.sort(errs)}
  end

  defp check(name, v, allowed) do
    key = known_atom(name)
    k = key && Schema.get(key)

    cond do
      is_nil(k) ->
        {:error, "#{name}: unknown key"}

      not Enum.any?(allowed, &(&1 in k.scopes)) ->
        {:error, "#{name}: not settable here (scopes #{inspect(k.scopes)}, needs one of #{inspect(allowed)})"}

      not type_ok?(k.type, v) ->
        {:error, "#{name}: expected #{k.type}, got #{inspect(v)}"}

      true ->
        check_value(name, key, k, v)
    end
  end

  defp check_value(name, key, k, v) do
    cond do
      key == :job_scheduler and v not in Polianka.Scheduler.names() ->
        {:error, "#{name}: expected one of #{Enum.join(Polianka.Scheduler.names(), ", ")}, got #{inspect(v)}"}

      (is_number(v) and k.min) && v < k.min ->
        {:error, "#{name}: #{v} is below the minimum #{k.min}"}

      (is_number(v) and k.max) && v > k.max ->
        {:error, "#{name}: #{v} is above the maximum #{k.max}"}

      true ->
        {:ok, key}
    end
  end

  defp known_atom(name) when is_atom(name), do: name

  defp known_atom(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  @doc false
  def type_ok?(t, v) when t in [:ms, :seconds, :int], do: is_integer(v)
  def type_ok?(:bool, v), do: is_boolean(v)
  def type_ok?(t, v) when t in [:string, :path], do: is_binary(v)
  def type_ok?(:list, v), do: is_list(v)
  def type_ok?(:map, v), do: is_map(v)
  def type_ok?(:any, _), do: true
  def type_ok?(:module, v), do: is_atom(v)
  def type_ok?(:fun, v), do: is_function(v)
  def type_ok?(_, _), do: false

  # ---- topic overrides ----

  @doc """
  Validate a topic override (`config.set` payload): known key, `:topic` in its scopes, type and bounds.
  `{:ok, atom}` or `{:error, message}`. A nil value (clear) is always fine for a known topic-scoped key.
  """
  @spec validate_topic(String.t() | atom, term) :: {:ok, atom} | {:error, String.t()}
  def validate_topic(name, nil) do
    key = known_atom(name)
    k = key && Schema.get(key)

    cond do
      is_nil(k) ->
        {:error, "#{name}: unknown key"}

      :topic not in k.scopes ->
        {:error, "#{name}: not settable here (scopes #{inspect(k.scopes)}, needs one of [:topic])"}

      true ->
        {:ok, key}
    end
  end

  def validate_topic(name, value), do: check(name, value, [:topic])

  defp known(name),
    do:
      if(known_atom(name) && Schema.get(known_atom(name)),
        do: {:ok, known_atom(name)},
        else: {:error, "#{name}: unknown key"}
      )

  @doc "Remember the validated overrides of `topic` (called by the topic server when it folds a `config.set`)."
  @spec put_topic(String.t(), map) :: :ok
  def put_topic(topic, map) when is_binary(topic) and is_map(map) do
    if map == %{},
      do: :persistent_term.erase({__MODULE__, :topic, topic}),
      else: :persistent_term.put({__MODULE__, :topic, topic}, map)

    :ok
  end

  @doc "The overrides of `topic`, `%{atom => value}`."
  @spec topic_overrides(String.t()) :: map
  def topic_overrides(topic), do: :persistent_term.get({__MODULE__, :topic, topic}, %{})

  @doc """
  Override `key` for `topic` (a `config.set` event appended to the topic, `value` nil clears it).
  The key must allow topic scope: a user-only key is refused here and by the reducer.
  """
  @spec set(atom, term, keyword) :: :ok | {:error, String.t()}
  def set(key, value, opts) when is_atom(key) do
    topic = Keyword.fetch!(opts, :topic)

    with {:ok, _} <- validate_topic(key, value) do
      ev = %{
        "type" => "config.set",
        "payload" => %{"key" => Atom.to_string(key), "topic" => topic, "value" => value, "actor" => opts[:actor]}
      }

      with {:ok, _} <- Polianka.Topic.ensure_started(topic),
           r when r == :ok or elem(r, 0) == :ok <- Polianka.Topic.append(topic, [ev]) do
        :ok
      else
        other -> {:error, "could not append: #{inspect(other)}"}
      end
    end
  end

  @doc """
  Write `key` into the user layer file (`~/.config/polianka/config.toml`), or remove it when `value` is nil, then
  reload. The key must be user-settable and the value valid; comments and unrelated lines of the file stay.
  """
  @spec write_user(atom, term) :: :ok | {:error, String.t()}
  def write_user(key, value) when is_atom(key) do
    path = files()[:user]
    name = Atom.to_string(key)

    with true <- is_binary(path) or {:error, "no user config file"},
         {:ok, _} <- if(is_nil(value), do: known(name), else: check(name, value, [:user])) do
      text = if File.exists?(path), do: File.read!(path), else: ""
      new = if is_nil(value), do: Toml.delete(text, name), else: Toml.put(text, name, value)

      case Fsync.write_atomic(path, new) do
        :ok -> reload_user()
        other -> {:error, "could not write #{path}: #{inspect(other)}"}
      end
    end
  end

  @doc """
  Write `text` as the install layer file (`files()[:install]`, `<hub data dir>/config.toml`), then reload. The text
  is parsed and validated whole first; an existing file is kept unless `force: true`. Written atomically, mode 0600.
  `{:ok, path, keys}` (the keys set, sorted) or `{:error, [message]}`; nothing is written on an error.
  """
  @spec write_install(String.t(), keyword) :: {:ok, Path.t(), [String.t()]} | {:error, [String.t()]}
  def write_install(text, opts \\ []) when is_binary(text) do
    path = files()[:install]

    with true <- is_binary(path) or {:error, ["no install config file on this node"]},
         {:ok, raw} <- toml(text, "config"),
         {:ok, _} <- validate(raw),
         true <-
           opts[:force] == true or not File.exists?(path) or
             {:error, ["#{path} exists: rerun with --force to replace it"]},
         :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- Fsync.write_atomic(path, text),
         :ok <- File.chmod(path, 0o600),
         :ok <- reload_install(path) do
      {:ok, path, raw |> Map.keys() |> Enum.sort()}
    else
      {:error, msgs} when is_list(msgs) -> {:error, msgs}
      {:error, msg} when is_binary(msg) -> {:error, [msg]}
      other -> {:error, ["could not write #{path}: #{inspect(other)}"]}
    end
  end

  @doc """
  First boot of a hub: copy the staged file `seed` (app env `:config_install_seed`, from `POLIANKA_CONFIG_SEED`) into
  the install layer file through `write_install/2`, so it is validated whole and written atomically. Never
  overwrites: `:kept` when the install file exists, `:none` without a seed, else what `write_install/2` returns.
  """
  @spec seed_install(Path.t() | nil) :: :none | :kept | {:ok, Path.t(), [String.t()]} | {:error, [String.t()]}
  def seed_install(seed \\ Application.get_env(:polianka, :config_install_seed)) do
    path = files()[:install]

    cond do
      seed in [nil, ""] -> :none
      not is_binary(path) or File.exists?(path) -> :kept
      true -> seed |> File.read() |> seed_text(seed)
    end
  end

  defp seed_text({:ok, text}, _seed), do: write_install(text)
  defp seed_text({:error, reason}, seed), do: {:error, ["#{seed}: #{:file.format_error(reason)}"]}

  @doc """
  Hub boot: rewrite renamed keys (`human_name` is now `user_display_name`) in the install layer file, in place. Only
  those `key =` lines change (an old line is dropped when the new key is already set); the result is validated whole
  and written atomically, mode 0600, then the install layer is reloaded. `:none` when nothing needs renaming,
  `{:ok, path, ["old -> new"]}`, or `{:error, [message]}` with the file left as it was.
  """
  @spec rename_install_keys(Path.t() | nil) :: :none | {:ok, Path.t(), [String.t()]} | {:error, [String.t()]}
  def rename_install_keys(path \\ files()[:install]) do
    with true <- is_binary(path) || :none,
         {:ok, text} <- File.read(path),
         {:ok, raw} <- toml(text, path),
         [_ | _] = renames <- Enum.filter(@renamed, fn {old, _} -> Map.has_key?(raw, old) end) do
      rename_keys(path, text, raw, renames)
    else
      {:error, :enoent} -> :none
      {:error, msgs} when is_list(msgs) -> {:error, msgs}
      {:error, reason} -> {:error, ["#{path}: #{:file.format_error(reason)}"]}
      _ -> :none
    end
  end

  # installs from before the job_scheduler setting ran LSF: their install file is pinned to it once
  @pins [{"job_scheduler", "lsf"}, {"job_host_example", "login1.int.janelia.org"}]

  @doc """
  Hub boot: an install layer file written before `job_scheduler` existed keeps the LSF behaviour it had, by
  appending `job_scheduler = "lsf"` (and the example login host, unless set) once. A file that sets
  `job_scheduler`, or no file, is left alone (`:none`). Validated whole, written atomically, mode 0600, the install
  layer reloaded: `{:ok, path, [key]}` or `{:error, [message]}` with the file left as it was.
  """
  @spec pin_install_keys(Path.t() | nil) :: :none | {:ok, Path.t(), [String.t()]} | {:error, [String.t()]}
  def pin_install_keys(path \\ files()[:install]) do
    with true <- is_binary(path) || :none,
         {:ok, text} <- File.read(path),
         {:ok, raw} <- toml(text, path),
         true <- not Map.has_key?(raw, "job_scheduler") || :none do
      pins = Enum.reject(@pins, fn {k, _} -> Map.has_key?(raw, k) end)
      lines = Enum.map_join(pins, fn {k, v} -> "#{k} = #{Toml.encode_value(v)}\n" end)
      write_renamed(path, insert_top_level(text, lines), Enum.map(pins, &elem(&1, 0)))
    else
      {:error, :enoent} -> :none
      {:error, msgs} when is_list(msgs) -> {:error, msgs}
      {:error, reason} -> {:error, ["#{path}: #{:file.format_error(reason)}"]}
      _ -> :none
    end
  end

  # top-level keys go before the first `[table]` header (after it they would belong to that table)
  defp insert_top_level(text, lines) do
    case Regex.run(~r/^[ \t]*\[/m, text, return: :index) do
      [{at, _}] ->
        binary_part(text, 0, at) <> lines <> binary_part(text, at, byte_size(text) - at)

      nil ->
        sep = if text == "" or String.ends_with?(text, "\n"), do: "", else: "\n"
        text <> sep <> lines
    end
  end

  defp rename_keys(path, text, raw, renames) do
    new_text = Enum.reduce(renames, text, fn {old, new}, acc -> rename_line(acc, old, new, Map.has_key?(raw, new)) end)
    write_renamed(path, new_text, Enum.map(renames, fn {old, new} -> "#{old} -> #{new}" end))
  end

  # the new key already set: drop the old line, else rename the key on its line (value and spacing kept)
  defp rename_line(text, old, _new, true), do: Regex.replace(~r/^[ \t]*#{Regex.escape(old)}[ \t]*=.*(\n|\z)/m, text, "")

  defp rename_line(text, old, new, false),
    do: Regex.replace(~r/^([ \t]*)#{Regex.escape(old)}([ \t]*=)/m, text, "\\1#{new}\\2")

  defp write_renamed(path, text, done) do
    with {:ok, raw} <- toml(text, path),
         {:ok, _} <- validate(raw),
         :ok <- Fsync.write_atomic(path, text),
         :ok <- File.chmod(path, 0o600),
         :ok <- reload_install(path) do
      {:ok, path, done}
    else
      {:error, msgs} when is_list(msgs) -> {:error, msgs}
      other -> {:error, ["could not rewrite #{path}: #{inspect(other)}"]}
    end
  end

  defp reload_install(path) do
    case reload(install: path) do
      :ok -> :ok
      {:error, errs} -> {:error, errs |> Map.values() |> List.flatten()}
    end
  end

  defp reload_user do
    case reload() do
      :ok -> :ok
      {:error, errs} -> {:error, errs |> Map.values() |> List.flatten() |> Enum.join("; ")}
    end
  end

  # error card: an event on the `_config` topic, best effort (no store, no card)
  defp report(errors) do
    ev = %{
      "type" => "config.invalid",
      "class" => "behavior",
      "origin" => "core",
      "ts" => DateTime.to_iso8601(DateTime.utc_now()),
      "payload" => %{"errors" => Map.new(errors, fn {l, m} -> {Atom.to_string(l), m} end)}
    }

    if Process.whereis(Polianka.EventStore) do
      Task.start(fn -> Polianka.EventStore.append(Polianka.EventStore, @topic, [ev]) end)
    end

    :ok
  end

  @doc "Topic that carries `config.invalid`."
  def topic, do: @topic
end
