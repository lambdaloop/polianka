defmodule Polianka.Root.Server.State do
  @moduledoc false
  # vsn 2: struct (vsn 1 was a plain map); acc/sub/sub_ref/seq for consume-confirmation
  @enforce_keys [:o, :topic]
  defstruct vsn: 2,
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
            late_done: nil

  @type t :: %__MODULE__{vsn: pos_integer(), o: keyword(), topic: String.t() | nil, root_sid: String.t() | nil}
end
