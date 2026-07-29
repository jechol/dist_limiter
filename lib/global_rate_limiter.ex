defmodule GlobalRateLimiter do
  @moduledoc """
  An in-memory sliding-window rate limiter for connected Erlang nodes.

  See `try_consume/3`, `consume/4`, and `remaining/2` for the public API.
  """

  @scope __MODULE__

  @type resource :: term()
  @type rate :: {window :: pos_integer(), limit :: non_neg_integer()}
  @type retry_after :: pos_integer()
  @type wait_timeout :: non_neg_integer() | :infinity

  @doc """
  Immediately tries to consume a count of resources.

  Returns `{:ok, remaining_count}` on success.

  Returns `{:error, {:rate_limited, retry_after}}` when current consumption
  leaves insufficient capacity. `retry_after` is a millisecond hint based on
  the current cluster snapshot.

  Returns `{:error, :count_exceeds_limit}` when `count` can never fit within
  the limit.

    ```
    iex> resource = {:ip, "a.b.c.d", :password_challenge, make_ref()}
    iex> GlobalRateLimiter.try_consume(resource, {60000, 1}, 1)
    {:ok, 0}
    iex> match?(
    ...>   {:error, {:rate_limited, retry_after}} when is_integer(retry_after),
    ...>   GlobalRateLimiter.try_consume(resource, {60000, 1}, 1)
    ...> )
    true
    ```
  """
  @spec try_consume(resource(), rate(), pos_integer()) ::
          {:ok, non_neg_integer()}
          | {:error, {:rate_limited, retry_after()} | :count_exceeds_limit}
  def try_consume(resource, {window, limit} = rate, count)
      when is_integer(window) and window > 0 and is_integer(limit) and limit >= 0 and
             is_integer(count) and count > 0 do
    case attempt_consume(resource, rate, count) do
      {:ok, remaining} -> {:ok, remaining}
      {:wait, retry_after} -> {:error, {:rate_limited, retry_after}}
      {:error, :count_exceeds_limit} -> {:error, :count_exceeds_limit}
    end
  end

  def try_consume(_resource, rate, count) do
    raise ArgumentError,
          "expected rate to be {positive_window, non_negative_limit} and count to be positive, " <>
            "got: rate=#{inspect(rate)}, count=#{inspect(count)}"
  end

  @doc """
  Waits up to `timeout` until a count can be consumed.

  The calling process is monitored while it waits. If it exits, its queue entry
  is removed without consuming anything.

  `timeout` is measured in milliseconds. Pass `:infinity` to wait without a
  deadline.

  Returns `{:error, :timeout}` when the timeout elapses, or
  `{:error, :count_exceeds_limit}` when `count` can never fit within the limit.

      iex> resource = {:job, make_ref()}
      iex> GlobalRateLimiter.consume(resource, {60_000, 1}, 1, :infinity)
      {:ok, 0}
  """
  @spec consume(resource(), rate(), pos_integer(), wait_timeout()) ::
          {:ok, non_neg_integer()}
          | {:error, :timeout | :count_exceeds_limit}
  def consume(resource, {window, limit} = rate, count, timeout)
      when is_integer(window) and window > 0 and is_integer(limit) and limit >= 0 and
             is_integer(count) and count > 0 and
             (timeout == :infinity or (is_integer(timeout) and timeout >= 0)) do
    GlobalRateLimiter.Waiter.wait(resource, rate, count, timeout)
  end

  def consume(_resource, rate, count, timeout) do
    raise ArgumentError,
          "expected rate to be {positive_window, non_negative_limit}, count to be positive, " <>
            "and timeout to be a non-negative integer or :infinity, " <>
            "got: rate=#{inspect(rate)}, count=#{inspect(count)}, timeout=#{inspect(timeout)}"
  end

  @doc """
  Gets the remaining count for the given resource and rate.

    ```
    iex> resource = {:ip, "a.b.c.d", :sign_up, make_ref()}
    iex> GlobalRateLimiter.remaining(resource, {60000, 1})
    1
    iex> GlobalRateLimiter.try_consume(resource, {60000, 1}, 1)
    {:ok, 0}
    iex> GlobalRateLimiter.remaining(resource, {60000, 1})
    0
    ```
  """
  @spec remaining(resource(), rate()) :: non_neg_integer()
  def remaining(resource, {window, limit} = rate)
      when is_integer(window) and window > 0 and is_integer(limit) and limit >= 0 do
    with_resource_lock(resource, rate, fn ->
      {consumed, _expirations} = get_snapshot(resource, rate)
      max(limit - consumed, 0)
    end)
  end

  def remaining(_resource, rate) do
    raise ArgumentError,
          "expected rate to be {positive_window, non_negative_limit}, got: #{inspect(rate)}"
  end

  @doc false
  def attempt_consume(_resource, {_window, limit}, count) when count > limit do
    {:error, :count_exceeds_limit}
  end

  def attempt_consume(resource, {_window, limit} = rate, count) do
    with_resource_lock(resource, rate, fn ->
      {consumed, expirations} = get_snapshot(resource, rate)

      if consumed + count <= limit do
        :ok = increment_local_counter(resource, rate, count)
        {:ok, limit - consumed - count}
      else
        needed = consumed + count - limit
        {:wait, retry_after(expirations, needed)}
      end
    end)
  end

  defp with_resource_lock(resource, rate, fun) do
    lock_id = {{@scope, group(resource, rate)}, self()}
    :global.trans(lock_id, fun)
  end

  defp get_snapshot(resource, {window, _limit} = rate) do
    resource
    |> get_counters(rate)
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

  defp increment_local_counter(resource, rate, count) do
    group = group(resource, rate)

    case :pg.get_local_members(@scope, group) do
      [counter | _duplicates] ->
        case GlobalRateLimiter.Counter.increment(counter, count) do
          :ok -> :ok
          {:error, :not_found} -> increment_local_counter(resource, rate, count)
        end

      [] ->
        {:ok, _counter} =
          DynamicSupervisor.start_child(
            GlobalRateLimiter.DynamicSupervisor,
            %{
              id: {GlobalRateLimiter.Counter, group},
              start: {GlobalRateLimiter.Counter, :start_link, [{group, rate, count}]},
              restart: :transient
            }
          )

        :ok
    end
  end

  defp get_counters(resource, rate) do
    :pg.get_members(@scope, group(resource, rate))
  end

  defp group(resource, rate), do: {resource, rate}
end
