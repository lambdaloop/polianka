defmodule PoliankaWeb.Sidebar.Events do
  @moduledoc """
  The sidebar's browser events, attached to every page that hosts it (`PoliankaWeb.Sidebar.on_mount/4`):
  link prefetch, which topics show completed sessions, stars/pictures/sentences, and the order hold.
  """
  alias PoliankaWeb.Sidebar

  # hover on a session link: read its first page now so the click renders from the snapshot
  @doc false
  def prefetch("prefetch", %{"href" => "/n/" <> nid}, s) do
    nid = nid |> String.split(["/", "?", "#"], parts: 2) |> hd()
    if nid != "" and Phoenix.LiveView.connected?(s), do: Task.start(fn -> PoliankaWeb.SessionLive.warm(nid) end)
    {:halt, s}
  end

  def prefetch(_, _, s), do: {:cont, s}

  # Completed sessions are most of the sidebar (211 of 237 here, 80% of its HTML) and hidden until "show completed"
  # is pressed, so they are only rendered for the topics the browser asked for (its SideTree hook sends the
  # list it keeps in localStorage on mount and on every toggle). Everything else ships without them.
  @doc false
  def side_done("side_done", %{"keys" => keys}, s) when is_list(keys) do
    open = keys |> Enum.filter(&is_binary/1) |> Enum.take(200) |> MapSet.new()
    {:halt, s |> Phoenix.Component.assign(:side_done_open, open) |> Sidebar.put_side(s.assigns[:side])}
  end

  def side_done(_, _, s), do: {:cont, s}

  # Stars, topic pictures and sentences (PoliankaWeb.SidebarPrefs, the same on every device)
  # change one row of the page, not the model: they are clicked here, saved, and redrawn from the shared copy.
  @doc false
  def side_prefs_event("side_star", %{"id" => id}, s) when is_binary(id) do
    alias PoliankaWeb.SidebarPrefs, as: P

    r =
      if byte_size(id) in 1..80 do
        P.toggle_star(id)
      else
        {:error, :bad_id}
      end

    {:halt, s |> prefs_result(r) |> Sidebar.put_side(s.assigns[:side])}
  end

  def side_prefs_event("side_pic", %{"tid" => tid, "pic" => pic}, s) when is_binary(tid) and is_binary(pic) do
    {:halt, s |> prefs_result(PoliankaWeb.SidebarPrefs.set_pic(tid, pic)) |> Sidebar.put_side(s.assigns[:side])}
  end

  def side_prefs_event("side_note", %{"tid" => tid, "text" => text}, s) when is_binary(tid) and is_binary(text) do
    {:halt, s |> prefs_result(PoliankaWeb.SidebarPrefs.set_note(tid, text)) |> Sidebar.put_side(s.assigns[:side])}
  end

  def side_prefs_event(_, _, s), do: {:cont, s}

  defp prefs_result(s, {:error, _}),
    do:
      Phoenix.LiveView.push_event(s, "toast", %{kind: "err", text: "Could not save that change. Try again in a moment."})

  defp prefs_result(s, _), do: s

  # The browser holds the topic order while the pointer, a touch, focus or a scroll is in the sidebar (its
  # SideTree hook, released a moment after), so a re-sort never moves a row under her hand; on release the
  # page sorts again and the hook slides the moved rows (transform only, no layout shift).
  @doc false
  def side_hold("side_hold", %{"on" => on}, s) when is_boolean(on) do
    s = Phoenix.Component.assign(s, :side_hold, on)
    {:halt, if(on, do: s, else: Sidebar.put_side(s, s.assigns[:side]))}
  end

  def side_hold(_, _, s), do: {:cont, s}
end
