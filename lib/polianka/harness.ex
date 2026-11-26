defmodule Polianka.Harness do
  @moduledoc """
  What the edge needs from an agent harness, so a second harness can be added without touching the runtime (step 10).
  Four behaviours, one module may implement all of them (`Polianka.Harness.Jcode` does):

    * `Polianka.Harness` (this one): process lifecycle of a harness daemon
    * `Polianka.Harness.Wire`: connection, requests and frames
    * `Polianka.Harness.Models`: model catalog and thinking levels
    * `Polianka.Harness.Home`: where a session's run dir and socket live

  Call sites go through `Polianka.Harness.H`, which picks the module from `config :polianka, :harness`
  (default the jcode adapter) so a test installs a fake with `Application.put_env/3`.
  """

  @type run :: String.t()

  @callback ensure(opts :: keyword) :: term
  @callback binary(opt :: String.t() | nil) :: String.t() | nil
  @callback binary_id(bin :: String.t() | nil) :: String.t() | nil
  @callback launched_binary_id(run) :: String.t() | nil
  @callback stale_binary?(run, bin :: String.t() | nil) :: boolean
  @callback stale_sandbox(opts :: keyword) :: term
  @callback reap(run) :: term
  @callback sweep(root :: String.t(), keep :: [run], opts :: keyword) :: [term]
  @callback note_lost(run, why :: String.t()) :: term
  @callback take_lost_note(run) :: term
  @callback lost_text(note :: map | nil) :: String.t() | nil
  @callback ghosts?(run) :: boolean
  @callback kill_ghosts(run) :: term
  @callback child_procs(run) :: [term]
  @callback procs(run) :: [String.t()]
  @callback epoch(run | nil) :: String.t() | nil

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
end

defmodule Polianka.Harness.Models do
  @moduledoc "Harness behaviour, models group: provider routing, model specs and thinking levels."
  @callback provider_key(name :: String.t()) :: term
  @callback provider_of_model(id :: String.t()) :: String.t()
  @callback model_spec(provider :: String.t(), id :: String.t()) :: String.t()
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
end

defmodule Polianka.Harness.H do
  @moduledoc "Dispatch of every harness callback to the configured harness module (see `Polianka.Harness.impl/0`)."
  import Polianka.Harness, only: [impl: 0]

  def ensure(o), do: impl().ensure(o)
  def binary(o \\ nil), do: impl().binary(o)
  def binary_id(b), do: impl().binary_id(b)
  def launched_binary_id(r), do: impl().launched_binary_id(r)
  def stale_binary?(r, b), do: impl().stale_binary?(r, b)
  def stale_sandbox(o), do: impl().stale_sandbox(o)
  def reap(r), do: impl().reap(r)
  def sweep(root, keep, opts \\ []), do: impl().sweep(root, keep, opts)
  def note_lost(r, why), do: impl().note_lost(r, why)
  def take_lost_note(r), do: impl().take_lost_note(r)
  def lost_text(n), do: impl().lost_text(n)
  def ghosts?(r), do: impl().ghosts?(r)
  def kill_ghosts(r), do: impl().kill_ghosts(r)
  def child_procs(r), do: impl().child_procs(r)
  def procs(r), do: impl().procs(r)
  def epoch(r), do: impl().epoch(r)

  def handshake(o), do: impl().handshake(o)
  def adopt(c, s, i, o), do: impl().adopt(c, s, i, o)
  def request(c, b, t \\ 5_000), do: impl().request(c, b, t)
  def cast(c, b), do: impl().cast(c, b)
  def detach(c), do: impl().detach(c)

  def provider_key(n), do: impl().provider_key(n)
  def provider_of_model(i), do: impl().provider_of_model(i)
  def model_spec(p, i), do: impl().model_spec(p, i)
  def effort(l), do: impl().effort(l)
  def apply_thinking(r, l), do: impl().apply_thinking(r, l)
  def refusal(e), do: impl().refusal(e)
  def live(r, o \\ []), do: impl().live(r, o)
  def unavailable_after_auth_refresh(r, p, i, o \\ []), do: impl().unavailable_after_auth_refresh(r, p, i, o)

  def api_socket(run), do: impl().api_socket(run)
end
