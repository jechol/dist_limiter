defmodule GlobalRateLimiter.Limit do
  @moduledoc """
  A rate limit definition: a resource identity plus its sliding window and
  limit.

  Build one with `new/2` and pass it to the `GlobalRateLimiter` functions.

  The whole struct identifies the tracked consumption group. The same resource
  with a different window or limit is tracked independently, and changing a
  limit's window or limit value starts a fresh consumption history.
  """

  @enforce_keys [:resource, :window, :limit]
  defstruct [:resource, :window, :limit]

  @type t :: %__MODULE__{
          resource: term(),
          window: pos_integer(),
          limit: non_neg_integer()
        }

  @doc """
  Builds a limit that allows `:limit` consumptions within any sliding `:window`
  milliseconds.

  The resource may be any Erlang term. Include every dimension that should
  have an independent limit.

    ```
    iex> GlobalRateLimiter.Limit.new({:password_challenge, "192.0.2.10"}, window: 60_000, limit: 3)
    %GlobalRateLimiter.Limit{resource: {:password_challenge, "192.0.2.10"}, window: 60_000, limit: 3}
    ```
  """
  @spec new(term(), window: pos_integer(), limit: non_neg_integer()) :: t()
  def new(resource, options) when is_list(options) do
    build(resource, Keyword.fetch!(options, :window), Keyword.fetch!(options, :limit))
  end

  defp build(resource, window, limit)
       when is_integer(window) and window > 0 and is_integer(limit) and limit >= 0 do
    %__MODULE__{resource: resource, window: window, limit: limit}
  end

  defp build(_resource, window, limit) do
    raise ArgumentError,
          "expected window to be a positive integer in milliseconds and limit to be " <>
            "a non-negative integer, got: window=#{inspect(window)}, limit=#{inspect(limit)}"
  end
end
