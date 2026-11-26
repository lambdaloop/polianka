defmodule Polianka.Edge.Commands.Message do
  @moduledoc "Pure part of the `rpc`/`send` family (step 10): which rpc a command carries and who stopped an abort."

  @doc "`{rpc, cmd_id}` of a message command; a human abort carries who stopped the turn (`now_ms` injected)."
  @spec normalize(map, integer) :: {map, term}
  def normalize(c, now_ms) do
    r = c["rpc"] || get_in(c, ["args", "rpc"]) || c["args"] || c
    cid = c["cmd_id"] || c["id"]

    if is_map(r) and r["type"] == "abort" and r["send_now"] != true and c["actor"] in [nil, "human", "lili"] do
      by = %{"by" => "lili", "via" => c["via"], "at" => now_ms, "cmd" => cid}
      {Map.put(r, "stopped_by", by |> Enum.reject(fn {_, v} -> is_nil(v) end) |> Map.new()), cid}
    else
      {r, cid}
    end
  end
end
