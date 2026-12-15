defmodule PoliankaWeb.ChatWidthTest do
  use ExUnit.Case, async: true

  # The topic manager chat uses the same column width as a session chat (720px, chat redesign v37): no wider 1100px override
  test "manager chat shares the session chat width (no 1100px topic override)" do
    css = File.read!(Path.join(:code.priv_dir(:polianka), "static/core.css"))

    refute css =~ "min(1100px"
    assert css =~ "@media (min-width:861px){.main.sessmain .composer{--phw:min(720px"
    # The topic composer is sized to its chat column (no 12px inset from the 720px cap)
    assert css =~ ".main.topicmain .qgrid>.qchat>.composer{--phw:min(720px,100%);padding-inline:0}"
  end
end
