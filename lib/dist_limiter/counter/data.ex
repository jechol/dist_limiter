defmodule DistLimiter.Counter.Data do
  @moduledoc false
  alias __MODULE__

  defstruct window: nil, records: [], total: 0

  def new(window) do
    %Data{window: window}
  end

  def append(%Data{window: window, records: records} = data, {time, _count} = record) do
    records =
      [record | records]
      |> Enum.take_while(fn {recorded_at, _count} -> recorded_at >= time - window end)

    total = Enum.reduce(records, 0, fn {_time, count}, sum -> sum + count end)
    %Data{data | records: records, total: total}
  end

  def count_sum(%Data{records: records}, min_ts) do
    records
    |> Stream.take_while(fn {ts, _count} -> ts >= min_ts end)
    |> Stream.map(fn {_ts, count} -> count end)
    |> Enum.sum()
  end
end
