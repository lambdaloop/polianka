defmodule Polianka.Tools.HubWatchDescTest do
  # shared-edits J: the hub_watch description leads with the templates, so a session picks one before writing a check
  use ExUnit.Case, async: true

  test "the hub_watch description starts with every template and the timer kind" do
    desc = Polianka.Tools.Defs.get("hub_watch")["description"]
    assert desc =~ ~r/\ATemplates: /
    [first | _] = String.split(desc, ".", parts: 2)
    for t <- Polianka.Watches.Templates.names() ++ ["timer"], do: assert(first =~ t, "#{t} missing from: #{first}")
    assert desc =~ "Hand-written check only if none fits."
  end
end
