defmodule GlobalRateLimiter.Counter.DataTest do
  use ExUnit.Case, async: true

  alias GlobalRateLimiter.Counter.Data

  test "append keeps only records inside the sliding window" do
    data =
      Data.new(1_000)
      |> Data.append({0, 2})
      |> Data.append({500, 3})
      |> Data.append({1_000, 5})
      |> Data.append({1_501, 7})

    assert data.records == [{1_501, 7}, {1_000, 5}]
  end

  test "append keeps records on the window boundary" do
    data =
      Data.new(1_000)
      |> Data.append({1_000, 2})
      |> Data.append({2_000, 3})

    assert data.records == [{2_000, 3}, {1_000, 2}]
  end

  test "snapshot returns the count and time until each record expires" do
    data =
      Data.new(1_000)
      |> Data.append({1_000, 2})
      |> Data.append({1_500, 3})
      |> Data.append({2_000, 5})

    assert Data.snapshot(data, 2_000, 1_000) ==
             {10, [{1, 2}, {501, 3}, {1_001, 5}]}

    assert Data.snapshot(data, 2_000, 499) == {5, [{500, 5}]}
    assert Data.snapshot(data, 3_001, 1_000) == {0, []}
  end
end
