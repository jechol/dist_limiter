defmodule GlobalRateLimiter.Counter.Data do
  @moduledoc false
  alias __MODULE__

  defstruct window: nil, records: []

  def new(window) do
    %Data{window: window}
  end

  def append(%Data{window: window, records: records} = data, {time, _count} = record) do
    records =
      [record | records]
      |> Enum.take_while(fn {recorded_at, _count} -> recorded_at >= time - window end)

    %Data{data | records: records}
  end

  def snapshot(%Data{records: records}, now, window) do
    records
    |> Enum.take_while(fn {recorded_at, _count} -> recorded_at >= now - window end)
    |> Enum.reduce({0, []}, fn {recorded_at, count}, {total, expirations} ->
      expires_in = max(recorded_at + window - now + 1, 1)
      {total + count, [{expires_in, count} | expirations]}
    end)
  end
end
