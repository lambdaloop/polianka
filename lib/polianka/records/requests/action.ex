defmodule Polianka.Records.Requests.Action do
  @moduledoc """
  Owner reconciler for `action` requests: one run of a topic action (a `.pi/hub.json` action) as a record. The id is
  the run id, so a run ends in exactly one durable verdict (the store refuses a second end state). The owner is the
  run host: `"node:<topic>"` for an ordinary run, `"hub"` for a hub-release run (`Polianka.Actions.HubRelease`).

  `data`: `name`, `args`, `os_pid`, `boot_id`, `start_ticks`, `started_ms`, `last_output_ms` (plus `argv`, `cwd`,
  `log` for a run the reconciler starts itself). States: `new -> accepted -> running -> done | failed | cancelled`.

    * Per-name queue: the head is the oldest open request of the same name on the topic. A running head whose child
      is gone does not count, so a dead head never blocks the next one. A queued request whose `deadline_ms` passed
      ends `failed` "deadline passed ...".
    * `running`: the child is checked by os pid, boot id and start time (`Polianka.Actions.Liveness`). A child that is
      gone ends `failed` "child gone (...)" unless it left a verdict; the runner sweeps on start, so a restart of the
      run host fails its ghosts at once. No output for `action_silent_min` minutes (default 10) writes one running
      step "no output since <iso time>" (monitor `NoSilentRun`).

  A run the actions server (`Polianka.Actions.Server`) started is mirrored here (`Polianka.Actions.Mirror`,
  `host: "server"`) and already `running`, so the reconciler never starts it a second time.
  """

  use Polianka.Records.Reconciler

  alias Polianka.Records.{Record, Requests}

  @kind "action"
  @open ~w(new accepted running)

  def kind, do: @kind

  @doc "Owner of a run of `name` on `topic`: the hub for a hub-release run, else the topic's node."
  def owner(topic, name), do: if(Polianka.Actions.HubRelease.forwarded?(name), do: "hub", else: Requests.owner(topic))

  def submit(store, writer, topic, id, data, opts \\ []) do
    data = Map.new(data, fn {k, v} -> {to_string(k), v} end)
    owner = opts[:owner] || owner(topic, data["name"])
    Requests.submit(store, writer, @kind, id, Keyword.merge([topic: topic, owner: owner, data: data], opts))
  end

  @doc "Silence threshold in ms (`action_silent_min`, default 10 minutes)."
  def silent_ms, do: Polianka.Config.get(:action_silent_min) * 60_000

  @impl true
  def fetch(_key, _state), do: {:ok, :deferred}

  @impl true
  def reconcile(%Record{} = r, _actual, state) do
    fx = Requests.fx(state, __MODULE__.World)

    cond do
      r.topic == nil -> :unchanged
      r.state in ~w(new accepted) -> queued(r, fx, state)
      r.state == "running" -> running(r, fx, state)
      true -> :unchanged
    end
  end

  defp queued(r, fx, state) do
    now = now(fx)

    cond do
      is_integer(r.deadline_ms) and r.deadline_ms < now ->
        {:error, "deadline passed at #{iso(r.deadline_ms)} before it started"}

      (head = head(r, fx, state)) != r.id ->
        if r.state == "new", do: {:advance, "accepted", "queued behind #{head}"}, else: :unchanged

      true ->
        start_once(r, fx, now)
    end
  end

  # a pass that crashed (or read a stale request) after the start must find that run, never start a second one
  defp start_once(r, fx, now) do
    case find(fx, r) do
      {:ok, ident} -> {:advance, "running", "found the run started before", Map.put(ident, "started_ms", now)}
      {:error, cause} -> {:error, "start failed: #{cause}"}
      :none -> start(r, fx, now)
    end
  end

  defp start(r, fx, now) do
    case fx.start(r.id, r.data) do
      {:ok, ident} -> {:advance, "running", "started", Map.put(ident, "started_ms", now)}
      {:error, cause} -> {:error, "start failed: #{cause}"}
    end
  end

  defp find(fx, r), do: if(function_exported?(fx, :find, 2), do: fx.find(r.id, r.data), else: :none)

  defp running(%Record{data: d}, fx, _state) do
    case fx.status(d) do
      {:done, true, line} ->
        {:advance, "done", line, %{"result" => %{"ok" => true}}}

      {:done, false, line} ->
        {:advance, "failed", line, %{"result" => %{"ok" => false}}}

      {:gone, cause} ->
        {:error, "child gone (#{cause})"}

      :running ->
        silent(d, fx)
    end
  end

  defp silent(d, fx) do
    last = fx.last_output_ms(d) || d["last_output_ms"] || d["started_ms"]
    now = now(fx)

    if is_integer(last) and now - last > silent_ms() and d["silent_since"] != last,
      do: {:advance, "running", "no output since #{iso(last)}", %{"silent_since" => last, "last_output_ms" => last}},
      else: :unchanged
  end

  # oldest open request of the same name on the topic; a running one whose child is gone is not a head
  defp head(r, fx, state) do
    Requests.open(Requests.store_of(state), kinds: [@kind])
    |> Enum.filter(&(&1.topic == r.topic and &1.state in @open and &1.data["name"] == r.data["name"]))
    |> Enum.reject(&(&1.state == "running" and match?({:gone, _}, fx.status(&1.data))))
    |> Enum.sort_by(&{if(&1.state == "running", do: 0, else: 1), &1.seq})
    |> case do
      [h | _] -> h.id
      [] -> r.id
    end
  end

  defp now(fx), do: if(function_exported?(fx, :now_ms, 0), do: fx.now_ms(), else: System.system_time(:millisecond))

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()
end

defmodule Polianka.Records.Requests.Action.World do
  @moduledoc """
  Real effects of an action request: start a detached child (`sh -c`, own session, output to the log, exit code to
  `<log>.exit`), check it by os pid, boot id and start time, read the last output time from the log.

  A start happens once per run: `start/2` first creates `<log>.launch` exclusively and the child writes its pid to
  `<log>.pid` before anything else, so `find/2` (and a second `start/2`) finds the first run instead of starting
  another one.
  """

  alias Polianka.Actions.Liveness
  alias Polianka.Persist.Raw

  @doc "The run started before for this id: `{:ok, ident}`, `:none` when none was launched, or `{:error, why}`."
  def find(id, d) do
    log = log(id, d)

    # a later pass (a retry after a crash) asks this: the launch script wrote its pid long before
    with true <- File.exists?(log <> ".launch"),
         {:ok, s} <- File.read(log <> ".pid"),
         {pid, _} <- Integer.parse(String.trim(s)) do
      {:ok, Map.merge(Liveness.ident(pid), %{"log" => log})}
    else
      false -> :none
      _ -> {:error, "a launch left no pid in #{log}.pid"}
    end
  end

  def start(id, d) do
    log = log(id, d)
    argv = d["argv"] || []

    if argv == [] do
      {:error, "no argv"}
    else
      File.mkdir_p!(Path.dirname(log))

      # the marker is created once: a second start finds the first run instead of launching another
      case Raw.create_new(:marker, log <> ".launch") do
        :ok -> launch(log, argv, d)
        {:error, :eexist} -> find(id, d)
      end
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp launch(log, argv, d) do
    File.rm(log <> ".exit")
    File.rm(log <> ".pid")
    cmd = Enum.map_join(argv, " ", &sq/1)

    script =
      "echo $$ >#{sq(log <> ".pid")}; (#{cmd}) >>#{sq(log)} 2>&1 </dev/null; echo $? >#{sq(log <> ".exit")}"

    # setsid: the child outlives the reconciler's process; its pid comes back on stdout
    {out, 0} =
      System.cmd("sh", ["-c", "setsid sh -c #{sq(script)} >/dev/null 2>&1 & echo $!"], cd: d["cwd"] || ".", env: [])

    pid = out |> String.trim() |> String.to_integer()
    {:ok, Map.merge(Liveness.ident(pid), %{"log" => log})}
  end

  defp log(id, d), do: d["log"] || Path.join(System.tmp_dir!(), "polianka-action-#{id}.log")

  def status(d) do
    case d["log"] && File.read(d["log"] <> ".exit") do
      {:ok, code} ->
        code = String.trim(code)
        {:done, code == "0", "#{d["name"]} exited #{code}"}

      _ ->
        case Liveness.check(d) do
          {:alive, _} -> :running
          {:gone, cause} -> {:gone, cause}
        end
    end
  end

  def last_output_ms(%{"log" => log}) when is_binary(log) do
    case File.stat(log, time: :posix) do
      {:ok, %{mtime: t}} -> t * 1000
      _ -> nil
    end
  end

  def last_output_ms(_d), do: nil

  defp sq(s), do: "'" <> String.replace(to_string(s), "'", "'\\''") <> "'"
end
