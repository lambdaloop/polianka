defmodule Polianka.Tools.Id do
  @moduledoc "ULIDs (Crockford base32, 48-bit ms time + 80 random bits) for outbox ids."
  import Bitwise
  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  def ulid(now_ms \\ System.system_time(:millisecond)) do
    <<n::128>> = <<now_ms::48, :crypto.strong_rand_bytes(10)::binary>>
    for i <- 25..0//-1, into: "", do: <<Enum.at(@alphabet, n >>> (i * 5) &&& 31)>>
  end
end
