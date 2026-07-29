defmodule DistLimiter do
  @scope __MODULE__

  @type resource :: term()
  @type rate :: {window :: pos_integer(), limit :: non_neg_integer()}

  @doc """
  Consumes a count of resources if available.

  Returns `{:ok, remaining_count}` on success.

  Returns `{:error, :overflow}` when the rate limit would be exceeded.

    ```
    iex> resource = {:ip, "a.b.c.d", :password_challenge, make_ref()}
    iex> DistLimiter.consume(resource, {60000, 1}, 1)
    {:ok, 0}
    iex> DistLimiter.consume(resource, {60000, 1}, 1)
    {:error, :overflow}
    ```
  """
  @spec consume(resource(), rate(), pos_integer()) ::
          {:ok, non_neg_integer()} | {:error, :overflow}
  def consume(resource, {window, limit} = rate, count)
      when is_integer(window) and window > 0 and is_integer(limit) and limit >= 0 and
             is_integer(count) and count > 0 do
    with_resource_lock(resource, rate, fn ->
      consumed = get_sum_of_consumption(resource, rate)

      if consumed + count <= limit do
        :ok = increment_local_counter(resource, rate, count)
        {:ok, limit - consumed - count}
      else
        {:error, :overflow}
      end
    end)
  end

  def consume(_resource, rate, count) do
    raise ArgumentError,
          "expected rate to be {positive_window, non_negative_limit} and count to be positive, " <>
            "got: rate=#{inspect(rate)}, count=#{inspect(count)}"
  end

  @doc """
  Gets the remaining count for the given resource and rate.

    ```
    iex> resource = {:ip, "a.b.c.d", :sign_up, make_ref()}
    iex> DistLimiter.get_remaining(resource, {60000, 1})
    1
    iex> DistLimiter.consume(resource, {60000, 1}, 1)
    {:ok, 0}
    iex> DistLimiter.get_remaining(resource, {60000, 1})
    0
    ```
  """
  @spec get_remaining(resource(), rate()) :: non_neg_integer()
  def get_remaining(resource, {window, limit} = rate)
      when is_integer(window) and window > 0 and is_integer(limit) and limit >= 0 do
    with_resource_lock(resource, rate, fn ->
      max(limit - get_sum_of_consumption(resource, rate), 0)
    end)
  end

  def get_remaining(_resource, rate) do
    raise ArgumentError,
          "expected rate to be {positive_window, non_negative_limit}, got: #{inspect(rate)}"
  end

  defp with_resource_lock(resource, rate, fun) do
    lock_id = {{@scope, group(resource, rate)}, self()}
    :global.trans(lock_id, fun)
  end

  defp get_sum_of_consumption(resource, {window, _limit} = rate) do
    resource
    |> get_counters(rate)
    |> Enum.reduce(0, fn counter, total ->
      total + DistLimiter.Counter.get_count(counter, window)
    end)
  end

  defp increment_local_counter(resource, rate, count) do
    group = group(resource, rate)

    case :pg.get_local_members(@scope, group) do
      [counter | _duplicates] ->
        case DistLimiter.Counter.increment(counter, count) do
          :ok -> :ok
          {:error, :not_found} -> increment_local_counter(resource, rate, count)
        end

      [] ->
        {:ok, _counter} =
          DynamicSupervisor.start_child(
            DistLimiter.DynamicSupervisor,
            %{
              id: {DistLimiter.Counter, group},
              start: {DistLimiter.Counter, :start_link, [{group, rate, count}]},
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
