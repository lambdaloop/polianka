defmodule Polianka.Watches.Eta do
  @moduledoc """
  Progress rate and ETA of a watch, from its progress samples. Pure: no clock, no storage.
  """

  # The DateTime range (year 0 to 9999), in ms since the Unix epoch.
  @min_ms -62_167_219_200_000
  @max_ms 253_402_300_799_999

  @doc """
  Least-squares slope of progress (%) against hours before `now`, from `{time_ms, pct}` points.
  0 when the times do not spread.
  """
  def slope_per_hour(points, now) do
    xs = Enum.map(points, fn {t, _} -> (t - now) / 3_600_000 end)
    ys = Enum.map(points, fn {_, y} -> y end)
    mx = Enum.sum(xs) / length(xs)
    my = Enum.sum(ys) / length(ys)

    {num, den} =
      Enum.zip(xs, ys)
      |> Enum.reduce({0, 0}, fn {x, y}, {a, b} -> {a + (x - mx) * (y - my), b + (x - mx) * (x - mx)} end)

    if den != 0, do: num / den, else: 0
  end

  @doc """
  The instant (ms) when progress reaches 100 at `slope` per hour, or nil.
  A slope that is float noise above zero projects past year 9999, and formatting that instant raised at every
  restart of the watch (a crash loop). The bounds are compared before dividing, so a tiny slope cannot overflow.
  """
  def instant(now, pct, slope) when slope > 0 do
    gap = (100 - pct) * 3_600_000

    if gap >= (@min_ms - now) * slope and gap <= (@max_ms - now) * slope do
      now + round(gap / slope)
    end
  end

  def instant(_now, _pct, _slope), do: nil
end
