defmodule Polianka.Harness do
  @moduledoc """
  What the edge needs from an agent harness, so a second harness can be added without touching the runtime (step 10).
  Six behaviours, one module may implement all of them (`Polianka.Harness.Jcode` does):

    * `Polianka.Harness` (this one): process lifecycle of a harness daemon
    * `Polianka.Harness.Wire`: connection, requests and frames
    * `Polianka.Harness.Session`: the requests a session server sends (send, steer, tool result, history ...)
    * `Polianka.Harness.Control`: the request bodies the edge runtime hands to a session (abort, set model ...)
    * `Polianka.Harness.Models`: model catalog and thinking levels
    * `Polianka.Harness.Home`: where a session's run dir and socket live, and the config it is seeded with

  Call sites go through `Polianka.Harness.H`, which picks the module from `config :polianka, :harness`
  (default the jcode adapter) so a test installs a fake with `Application.put_env/3`.
  """

  @type run :: String.t()

  @callback ensure(opts :: keyword) :: term
  @callback binary(opt :: String.t() | nil) :: String.t() | nil
  @callback binary_id(bin :: String.t() | nil) :: String.t() | nil
  @callback launched_binary_id(run) :: String.t() | nil
  @callback stale_binary?(run, bin :: String.t() | nil) :: boolean
  @callback stale_config?(run, home :: String.t() | nil) :: boolean
  @callback stale_sandbox(opts :: keyword) :: term
  @callback reap(run) :: term
  @callback reap(run, reason :: atom) :: term
  @callback sweep(root :: String.t(), keep :: [run], opts :: keyword) :: [term]
  @callback note_lost(run, why :: String.t()) :: term
  @callback take_lost_note(run) :: term
  @callback lost_text(note :: map | nil) :: String.t() | nil
  @callback ghosts?(run) :: boolean
  @callback kill_ghosts(run) :: term
  @callback child_procs(run) :: [term]
  @callback procs(run) :: [String.t()]
  @callback edge_id() :: String.t()

  @doc "The harness module for `opts` (a keyword or map with `:harness`), else the configured one."
  @spec impl(keyword | map) :: module
  def impl(opts) when is_list(opts), do: Keyword.get(opts, :harness) || impl()
  def impl(opts) when is_map(opts), do: Map.get(opts, :harness) || impl()

  @doc "The configured harness module (default the jcode adapter)."
  @spec impl() :: module
  def impl, do: Polianka.Config.get(:harness) || Polianka.Harness.Jcode
end

defmodule Polianka.Harness.Wire do
  @moduledoc "Harness behaviour, wire group: one connection per session, request/reply and fire-and-forget bodies."
  @callback handshake(opts :: keyword) :: {:ok, term, map} | {:error, term}
  @callback adopt(conn :: term, sock :: term, info :: map, owner :: pid) :: :ok | {:error, term}
  @callback request(conn :: term, body :: map, timeout :: timeout) :: term
  @callback cast(conn :: term, body :: map) :: term
  @callback detach(conn :: term) :: term
  @callback pause(conn :: term) :: term
  @callback resume(conn :: term) :: term
end

defmodule Polianka.Harness.Session do
  @moduledoc """
  Harness behaviour, session group: what a session server asks of its connection. `d` is the session data (it
  carries `conn`, the harness session id `jsid` and the delivery bookkeeping), so the wire shape of a request
  stays in the adapter. `send`, `history`, `peek` and `mark_saved` are request/reply (`{:ok, request_id}`), the
  others fire and forget.
  """
  @callback send(d :: map, msg :: map) :: {:ok, term} | {:error, term}
  @callback steer(d :: map, msg :: map, extra :: map) :: term
  @callback tool_result(d :: map, call_id :: String.t(), output :: String.t(), error :: String.t() | nil) :: term
  @callback background_tool(d :: map) :: term
  @callback cancel_queued(d :: map, client_ids :: [String.t()]) :: term
  @callback history(d :: map) :: {:ok, term} | {:error, term}
  @callback peek(d :: map, limit :: pos_integer) :: {:ok, term} | {:error, term}
  @callback mark_saved(d :: map, label :: String.t()) :: {:ok, term} | {:error, term}
  @callback configure_tools(d :: map, tools :: [map]) :: {:ok, term} | {:error, term}
  @callback control(d :: map, body :: map) :: term
  @callback ask(d :: map, body :: map) :: {:ok, term} | {:error, term}
  @callback epoch(d :: map) :: String.t() | nil
  @callback steer_urgent?(msg :: term) :: boolean
end

defmodule Polianka.Harness.Control do
  @moduledoc """
  Harness behaviour, control group: the opaque request bodies the edge runtime hands to a session (`Session.request`),
  built by the adapter so the runtime never spells a wire body. `kind/1` names what a body is for the session's
  own bookkeeping (a stop remembers what was queued, a bare queue clear drops the steers).
  """
  @callback abort(stopped_by :: String.t() | nil) :: map
  @callback steer_text(text :: String.t(), urgent :: boolean) :: map
  @callback clear() :: map
  @callback cancel_all_queued() :: map
  @callback set_model(spec :: String.t()) :: map
  @callback set_effort(level :: String.t()) :: map
  @callback pop_stopped_by(body :: map) :: {String.t() | nil, map}
  @callback compact() :: map
  @callback history() :: map
  @callback send_quiet(text :: String.t()) :: map
  @callback setting(body :: map) :: String.t() | nil
  @callback kind(body :: map) :: :abort | :cancel_all_queued | :cancel_queued | :set_model | :set_effort | :other
end

defmodule Polianka.Harness.Models do
  @moduledoc "Harness behaviour, models group: provider routing, model specs and thinking levels."
  @callback provider_key(name :: String.t()) :: term
  @callback provider_of_model(id :: String.t()) :: String.t()
  @callback model_spec(provider :: String.t(), id :: String.t()) :: String.t()
  @callback split_model(model :: String.t()) :: {String.t() | nil, String.t() | nil}
  @callback effort(level :: term) :: String.t()
  @callback apply_thinking(req :: term, level :: term) :: term
  @callback refusal(error :: term) :: term
  @callback live(req :: (map -> term), opts :: keyword) :: term
  @callback unavailable_after_auth_refresh(
              req :: (map -> term),
              provider :: String.t(),
              id :: String.t(),
              opts :: keyword
            ) :: term
end

defmodule Polianka.Harness.Home do
  @moduledoc "Harness behaviour, home group: the files a harness daemon keeps in a session's run dir."
  @callback api_socket(run :: String.t()) :: String.t()
  @callback home_layout(home :: String.t()) :: String.t()
  @callback seed_home(from :: String.t(), to :: String.t()) :: :ok
  @callback pin_effort(home :: String.t(), level :: String.t() | nil) :: :ok
  @callback follow_providers(home :: String.t(), user_home :: String.t()) :: :ok
end

defmodule Polianka.Harness.H do
  @moduledoc "Dispatch of every harness callback to the configured harness module (see `Polianka.Harness.impl/0`)."
  import Kernel, except: [send: 2]
  import Polianka.Harness, only: [impl: 0]

  def ensure(o), do: impl().ensure(o)
  def binary(o \\ nil), do: impl().binary(o)
  def binary_id(b), do: impl().binary_id(b)
  def launched_binary_id(r), do: impl().launched_binary_id(r)
  def stale_binary?(r, b), do: impl().stale_binary?(r, b)
  def stale_config?(r, h), do: impl().stale_config?(r, h)
  def stale_sandbox(o), do: impl().stale_sandbox(o)
  def reap(r), do: impl().reap(r)
  def reap(r, reason), do: impl().reap(r, reason)
  def sweep(root, keep, opts \\ []), do: impl().sweep(root, keep, opts)
  def note_lost(r, why), do: impl().note_lost(r, why)
  def take_lost_note(r), do: impl().take_lost_note(r)
  def lost_text(n), do: impl().lost_text(n)
  def ghosts?(r), do: impl().ghosts?(r)
  def kill_ghosts(r), do: impl().kill_ghosts(r)
  def child_procs(r), do: impl().child_procs(r)
  def procs(r), do: impl().procs(r)
  def edge_id, do: impl().edge_id()

  def handshake(o), do: impl().handshake(o)
  def adopt(c, s, i, o), do: impl().adopt(c, s, i, o)
  def request(c, b, t \\ 5_000), do: impl().request(c, b, t)
  def cast(c, b), do: impl().cast(c, b)
  def detach(c), do: impl().detach(c)
  def pause(c), do: impl().pause(c)
  def resume(c), do: impl().resume(c)

  def send(d, msg), do: impl().send(d, msg)
  def steer(d, msg, extra \\ %{}), do: impl().steer(d, msg, extra)
  def tool_result(d, cid, out, err \\ nil), do: impl().tool_result(d, cid, out, err)
  def background_tool(d), do: impl().background_tool(d)
  def cancel_queued(d, ids), do: impl().cancel_queued(d, ids)
  def history(d), do: impl().history(d)
  def peek(d, limit), do: impl().peek(d, limit)
  def mark_saved(d, label), do: impl().mark_saved(d, label)
  def configure_tools(d, tools), do: impl().configure_tools(d, tools)
  def control(d, body), do: impl().control(d, body)
  def ask(d, body), do: impl().ask(d, body)
  def epoch(d), do: impl().epoch(d)
  def steer_urgent?(m), do: impl().steer_urgent?(m)

  def abort(by \\ nil), do: impl().abort(by)
  def steer_text(text, urgent \\ false), do: impl().steer_text(text, urgent)
  def clear, do: impl().clear()
  def cancel_all_queued, do: impl().cancel_all_queued()
  def set_model(spec), do: impl().set_model(spec)
  def set_effort(level), do: impl().set_effort(level)
  def pop_stopped_by(body), do: impl().pop_stopped_by(body)
  def kind(body), do: impl().kind(body)
  def compact, do: impl().compact()
  def history, do: impl().history()
  def send_quiet(text), do: impl().send_quiet(text)
  def setting(body), do: impl().setting(body)

  def provider_key(n), do: impl().provider_key(n)
  def provider_of_model(i), do: impl().provider_of_model(i)
  def model_spec(p, i), do: impl().model_spec(p, i)
  def split_model(m), do: impl().split_model(m)
  def effort(l), do: impl().effort(l)
  def apply_thinking(r, l), do: impl().apply_thinking(r, l)
  def refusal(e), do: impl().refusal(e)
  def live(r, o \\ []), do: impl().live(r, o)
  def unavailable_after_auth_refresh(r, p, i, o \\ []), do: impl().unavailable_after_auth_refresh(r, p, i, o)

  def api_socket(run), do: impl().api_socket(run)
  def home_layout(home), do: impl().home_layout(home)
  def seed_home(from, to), do: impl().seed_home(from, to)
  def pin_effort(home, level), do: impl().pin_effort(home, level)
  def follow_providers(home, user_home), do: impl().follow_providers(home, user_home)
end
