defmodule Polianka.EdgeLink.Ulid do
  @moduledoc "ULID (Crockford base32, 48-bit ms time + 80 random bits): edge event ids, sortable by creation."
  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"

  def generate(ms \\ System.os_time(:millisecond)) do
    <<n::128>> = <<ms::48, :crypto.strong_rand_bytes(10)::binary>>
    for(i <- 25..0//-1, into: "", do: <<Enum.at(@alphabet, Bitwise.band(Bitwise.bsr(n, i * 5), 31))>>)
  end
end
