defmodule Polianka.Root.Server.State do
  @moduledoc false
  # vsn 3: stale_probe/stale_at (one stale-release probe in flight, answers applied in order)
  # vsn 2: struct (vsn 1 was a plain map); acc/sub/sub_ref/seq for consume-confirmation
  @enforce_keys [:o, :topic]
  defstruct vsn: 3,
            o: nil,
            topic: nil,
            root_sid: nil,
            file: nil,
            wr: nil,
            q: nil,
            wakes: [],
            obl: %{},
            ledger: [],
            view: %{},
            held: [],
            watch: nil,
            tasks: %{},
            flush_t: nil,
            sub: nil,
            sub_ref: nil,
            seq: 0,
            resume: %{},
            resume_t: nil,
            export_t: nil,
            notices: [],
            timings: %{},
            late_done: nil,
            stale_probe: nil,
            stale_at: 0

  @type t :: %__MODULE__{vsn: pos_integer(), o: keyword(), topic: String.t() | nil, root_sid: String.t() | nil}
end
