defmodule Polianka.Watches.Hub.Util do
  @moduledoc false
  require Logger

  @doc false
  def now(st), do: st.cfg.now.()

  @doc false
  def emit(st, type, node, payload, takeaway) do
    st.cfg.emit.(type, node, payload, takeaway)
  catch
    k, e -> Logger.warning("watch emit #{type} failed: #{inspect({k, e})}")
  end
end
