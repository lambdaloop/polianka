defmodule PoliankaWeb.NarrowLayoutTest do
  use ExUnit.Case, async: true

  # spec 2.7: below 760px claims stack, commit meta is one dim line, popups go full-screen, chrome rows never wrap
  test "core.css has the 760px narrow-screen rules" do
    css = File.read!(Path.join(:code.priv_dir(:polianka), "static/core.css"))
    [_, block] = String.split(css, "/* narrow screens (spec 2.7)", parts: 2)

    for sel <- [
          ".rp-cls .cl,.rp-cls .cl.key{grid-template-columns:1fr",
          ".rp-dev .cm-r{display:block",
          "dialog.cdlg,dialog.cdlg.rp-diffdlg{width:100vw",
          ".plk-pop .p-box{max-height:100dvh",
          ".rp-meta,.rp-k,"
        ],
        do: assert(block =~ sel, sel)

    assert block =~ "@media (max-width:760px)"
  end
end
