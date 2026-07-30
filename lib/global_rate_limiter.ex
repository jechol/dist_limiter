defmodule GlobalRateLimiter do
  @moduledoc """
  An in-memory sliding-window rate limiter for connected Erlang nodes.

  Build a limit with `GlobalRateLimiter.Limit.new/2`, then see `try_consume/2`,
  `consume/3`, and `remaining/1` for the public API.
  """

  alias GlobalRateLimiter.Limit

  @scope __MODULE__

  @type retry_after :: pos_integer()
  @type wait_timeout :: non_neg_integer() | :infinity

  @doc """
  Immediately tries to consume a count against the limit.

  Returns `{:ok, remaining_count}` on success.

  Returns `{:error, {:rate_limited, retry_after}}` when current consumption
  leaves insufficient capacity. `retry_after` is a millisecond hint based on
  the current cluster snapshot.

  Returns `{:error, :count_exceeds_limit}` when `count` can never fit within
  the limit.

    ```
    iex> limit = GlobalRateLimiter.Limit.new({:ip, "a.b.c.d", make_ref()}, window: 60_000, limit: 1)
    iex> GlobalRateLimiter.try_consume(limit, 1)
    {:ok, 0}
    iex> match?(
    ...>   {:error, {:rate_limited, retry_after}} when is_integer(retry_after),
    ...>   GlobalRateLimiter.try_consume(limit, 1)
    ...> )
    true
    ```
  """
  @spec try_consume(Limit.t(), pos_integer()) ::
          {:ok, non_neg_integer()}
          | {:error, {:rate_limited, retry_after()} | :count_exceeds_limit}
  def try_consume(%Limit{} = limit, count) when is_integer(count) and count > 0 do
    case attempt_consume(limit, count) do
      {:ok, remaining} -> {:ok, remaining}
      {:wait, retry_after} -> {:error, {:rate_limited, retry_after}}
      {:error, :count_exceeds_limit} -> {:error, :count_exceeds_limit}
    end
  end

  def try_consume(limit, count) do
    raise ArgumentError,
          "expected limit to be a GlobalRateLimiter.Limit and count to be a positive integer, " <>
            "got: limit=#{inspect(limit)}, count=#{inspect(count)}"
  end

  @doc """
  Waits up to `timeout` until a count can be consumed.

  The calling process is monitored while it waits. If it exits, its queue entry
  is removed without consuming anything.

  `timeout` is measured in milliseconds. Pass `:infinity` to wait without a
  deadline.

  Returns `{:error, :timeout}` when the timeout elapses, or
  `{:error, :count_exceeds_limit}` when `count` can never fit within the limit.

      iex> limit = GlobalRateLimiter.Limit.new({:job, make_ref()}, window: 60_000, limit: 1)
      iex> GlobalRateLimiter.consume(limit, 1, :infinity)
      {:ok, 0}
  """
  @spec consume(Limit.t(), pos_integer(), wait_timeout()) ::
          {:ok, non_neg_integer()}
          | {:error, :timeout | :count_exceeds_limit}
  def consume(%Limit{} = limit, count, timeout)
      when is_integer(count) and count > 0 and
             (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) do
    GlobalRateLimiter.Waiter.wait(limit, count, timeout)
  end

  def consume(limit, count, timeout) do
    raise ArgumentError,
          "expected limit to be a GlobalRateLimiter.Limit, count to be a positive integer, " <>
            "and timeout to be a non-negative integer or :infinity, " <>
            "got: limit=#{inspect(limit)}, count=#{inspect(count)}, timeout=#{inspect(timeout)}"
  end

  @doc """
  Gets the remaining count for the given limit.

    ```
    iex> limit = GlobalRateLimiter.Limit.new({:ip, "a.b.c.d", make_ref()}, window: 60_000, limit: 1)
    iex> GlobalRateLimiter.remaining(limit)
    1
    iex> GlobalRateLimiter.try_consume(limit, 1)
    {:ok, 0}
    iex> GlobalRateLimiter.remaining(limit)
    0
    ```
  """
  @spec remaining(Limit.t()) :: non_neg_integer()
  def remaining(%Limit{limit: max_count} = limit) do
    with_limit_lock(limit, fn ->
      {consumed, _expirations} = get_snapshot(limit)
      max(max_count - consumed, 0)
    end)
  end

  def remaining(limit) do
    raise ArgumentError,
          "expected limit to be a GlobalRateLimiter.Limit, got: #{inspect(limit)}"
  end

  @doc false
  def attempt_consume(%Limit{limit: max_count}, count) when count > max_count do
    {:error, :count_exceeds_limit}
  end

  def attempt_consume(%Limit{limit: max_count} = limit, count) do
    with_limit_lock(limit, fn ->
      {consumed, expirations} = get_snapshot(limit)

      if consumed + count <= max_count do
        :ok = increment_local_counter(limit, count)
        {:ok, max_count - consumed - count}
      else
        needed = consumed + count - max_count
        {:wait, retry_after(expirations, needed)}
      end
    end)
  end

  defp with_limit_lock(limit, fun) do
    lock_id = {{@scope, limit}, self()}
    :global.trans(lock_id, fun)
  end

  defp get_snapshot(%Limit{window: window} = limit) do
    @scope
    |> :pg.get_members(limit)
    |> Enum.reduce({0, []}, fn counter, {total, expirations} ->
      {count, counter_expirations} = GlobalRateLimiter.Counter.snapshot(counter, window)
      {total + count, counter_expirations ++ expirations}
    end)
  end

  defp retry_after(expirations, needed) do
    expirations
    |> Enum.sort_by(&elem(&1, 0))
    |> retry_after(needed, 0)
  end

  defp retry_after([{expires_in, count} | _expirations], needed, expired)
       when expired + count >= needed,
       do: expires_in

  defp retry_after([{_expires_in, count} | expirations], needed, expired),
    do: retry_after(expirations, needed, expired + count)

  defp increment_local_counter(limit, count) do
    case :pg.get_local_members(@scope, limit) do
      [counter | _duplicates] ->
        case GlobalRateLimiter.Counter.increment(counter, count) do
          :ok -> :ok
          {:error, :not_found} -> increment_local_counter(limit, count)
        end

      [] ->
        {:ok, _counter} =
          DynamicSupervisor.start_child(
            GlobalRateLimiter.DynamicSupervisor,
            %{
              id: {GlobalRateLimiter.Counter, limit},
              start: {GlobalRateLimiter.Counter, :start_link, [{limit, count}]},
              restart: :transient
            }
          )

        :ok
    end
  end
end
