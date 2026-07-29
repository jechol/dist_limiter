defmodule DistLimiter.Counter.DataTest do
  use ExUnit.Case, async: true

  alias DistLimiter.Counter.Data

  test "append keeps only records inside the sliding window" do
    data =
      Data.new(1_000)
      |> Data.append({0, 2})
      |> Data.append({500, 3})
      |> Data.append({1_000, 5})
      |> Data.append({1_501, 7})

    assert data.records == [{1_501, 7}, {1_000, 5}]
    assert data.total == 12
  end

  test "append keeps records on the window boundary" do
    data =
      Data.new(1_000)
      |> Data.append({1_000, 2})
      |> Data.append({2_000, 3})

    assert data.records == [{2_000, 3}, {1_000, 2}]
    assert data.total == 5
  end

  test "count_sum can query a narrower window than the stored window" do
    data =
      Data.new(1_000)
      |> Data.append({1_000, 2})
      |> Data.append({1_500, 3})
      |> Data.append({2_000, 5})

    assert Data.count_sum(data, 1_000) == 10
    assert Data.count_sum(data, 1_501) == 5
    assert Data.count_sum(data, 2_001) == 0
  end
end
