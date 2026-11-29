defmodule PoliankaWeb.WriteDetachTest do
  use ExUnit.Case, async: false

  alias PoliankaWeb.Components.Data
  alias PoliankaWeb.Controls.Helpers

  defmodule SlowActions do
    def slow_write(pid, ms) do
      Process.sleep(ms)
      send(pid, :write_finished)
      {:ok, :done}
    end
  end

  setup do
    Polianka.Config.put_test(:test_web_actions, SlowActions)
    :ok
  end

  test "Data.act past its cap answers :still_running and the write still completes" do
    assert {:error, :still_running} = Data.act(:slow_write, [self(), 150], 20)
    assert_receive :write_finished, 2_000
  end

  test "Data.act inside the cap returns the result" do
    assert {:ok, :done} = Data.act(:slow_write, [self(), 1], 2_000)
  end

  test "a menu action past its cap is not killed midway" do
    parent = self()
    fun = fn -> Process.sleep(150) && send(parent, :menu_finished) && {:ok, 1} end
    assert {:error, :still_running} = Helpers.safe(fun, 20)
    assert_receive :menu_finished, 2_000
    assert Helpers.err_text(:still_running) =~ "check before"
  end

  test "the page error text for a write still running is readable" do
    assert PoliankaWeb.HomeLive.Pages.format_err(:still_running) =~ "check before"
  end
end
