defmodule Polianka.Config do
  @moduledoc """
  Read tunables through `get/2`; never `Application.get_env(:polianka, ...)` outside this module.

  Resolution, first hit wins:

    1. a process-local test override (`put_test/2`, visible to the process and its `$callers`)
    2. project file `<cwd>/.polianka.toml`
    3. user file `~/.config/polianka/config.toml`
    4. app env (`config/*.exs`, `runtime.exs`, `Application.put_env` in tests)
    5. the default declared in `Polianka.Config.Schema`

  The two files are TOML (`Polianka.Config.Toml`) with flat `key = value` lines. A file is validated whole
  against the schema (known key, `:user` scope, type, bounds): one bad line rejects the file, the last good
  layer stays, the errors are kept in `errors/0` and a `config.invalid` event is appended to the `_config`
  topic when the store is up. `Polianka.Config.Loader` reloads on a changed mtime (5 s poll, which also works
  on network file systems).

  Layer 4 is the only place that reads the app env; every other module goes through here.
  """
  alias Polianka.Config.{Schema, Toml}
  alias Polianka.Config.Schema.Key

  @layers [:project, :user]
  @topic "_config"

  @doc "Effective value of `key`. `scope` is `:global` (default) or `topic: t` (topic overrides land in a later commit)."
  @spec get(atom, :global | keyword) :: term
  def get(key, scope \\ :global) when is_atom(key) do
    {value, _layer} = lookup(key, scope)
    value
  end

  @doc "The layer that decides `key`: `:test`, `:project`, `:user`, `:app_env` or `:default`."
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
  def module_opts(mod) when is_atom(mod), do: Application.get_env(:polianka, mod, [])

  @doc "Process-local override for tests, seen by this process and its `$callers`. Returns `:ok`."
  @spec put_test(atom, term) :: :ok
  def put_test(key, value) when is_atom(key) do
    schema!(key)
    :persistent_term.put({__MODULE__, :test, self(), key}, {value})
    if not :persistent_term.get({__MODULE__, :test_overrides}, false), do: :persistent_term.put({__MODULE__, :test_overrides}, true)
    :ok
  end

  @doc "Remove a `put_test/2` override."
  @spec delete_test(atom) :: :ok
  def delete_test(key) do
    :persistent_term.erase({__MODULE__, :test, self(), key})
    :ok
  end

  defp lookup(key, _scope) do
    k = schema!(key)

    with :error <- test_override(key),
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
    pids = [self() | Process.get(:"$callers", [])]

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

  @doc "Paths of the layer files, `[project: path | nil, user: path | nil]`."
  def files do
    [
      project: Application.get_env(:polianka, :config_project_file, Path.expand(".polianka.toml")),
      user: Application.get_env(:polianka, :config_user_file, Path.expand("~/.config/polianka/config.toml"))
    ]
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
        case load_file(path) do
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
      Enum.reduce(raw, {%{}, []}, fn {name, v}, {ok, errs} ->
        case check(name, v) do
          {:ok, key} -> {Map.put(ok, key, v), errs}
          {:error, msg} -> {ok, [msg | errs]}
        end
      end)

    if errs == [], do: {:ok, ok}, else: {:error, Enum.sort(errs)}
  end

  defp check(name, v) do
    key = known_atom(name)
    k = key && Schema.get(key)

    cond do
      is_nil(k) -> {:error, "#{name}: unknown key"}
      not Enum.any?([:global, :user], &(&1 in k.scopes)) -> {:error, "#{name}: not settable from a file (scopes #{inspect(k.scopes)})"}
      not type_ok?(k.type, v) -> {:error, "#{name}: expected #{k.type}, got #{inspect(v)}"}
      is_number(v) and k.min && v < k.min -> {:error, "#{name}: #{v} is below the minimum #{k.min}"}
      is_number(v) and k.max && v > k.max -> {:error, "#{name}: #{v} is above the maximum #{k.max}"}
      true -> {:ok, key}
    end
  end

  defp known_atom(name) when is_atom(name), do: name

  defp known_atom(name) when is_binary(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  defp type_ok?(t, v) when t in [:ms, :seconds, :int], do: is_integer(v)
  defp type_ok?(:bool, v), do: is_boolean(v)
  defp type_ok?(t, v) when t in [:string, :path], do: is_binary(v)
  defp type_ok?(:list, v), do: is_list(v)
  defp type_ok?(:map, v), do: is_map(v)
  defp type_ok?(_, _), do: false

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
