defmodule GlobalRateLimiter.Counter do
  @moduledoc false
  @behaviour :gen_statem

  alias GlobalRateLimiter.Limit

  @scope GlobalRateLimiter
  @call_timeout 5_000

  alias __MODULE__.Data

  def start_link({%Limit{}, _initial_count} = setup) do
    :gen_statem.start_link(__MODULE__, setup, [])
  end

  def init({%Limit{window: window} = limit, initial_count}) do
    :ok = :pg.join(@scope, limit, self())

    data =
      window
      |> Data.new()
      |> Data.append({now(), initial_count})

    {:ok, :counting, data}
  end

  def callback_mode, do: [:state_functions, :state_enter]

  def snapshot(pid, window) do
    try do
      :gen_statem.call(pid, {:snapshot, window}, @call_timeout)
    catch
      :exit, {:noproc, _} ->
        {0, []}

      :exit, {:normal, _} ->
        {0, []}

      :exit, {{:nodedown, _node}, _} ->
        {0, []}
    end
  end

  def increment(pid, count) do
    try do
      :gen_statem.call(pid, {:increment, count}, @call_timeout)
    catch
      :exit, {:noproc, _} -> {:error, :not_found}
      :exit, {:normal, _} -> {:error, :not_found}
    end
  end

  def counting(:enter, _old_state, %Data{window: window}) do
    {:keep_state_and_data, [{:state_timeout, window, :stop}]}
  end

  def counting(
        {:call, from},
        {:increment, count},
        data
      ) do
    {:repeat_state, Data.append(data, {now(), count}), [{:reply, from, :ok}]}
  end

  def counting(
        {:call, from},
        {:snapshot, window},
        data
      ) do
    {:keep_state_and_data, [{:reply, from, Data.snapshot(data, now(), window)}]}
  end

  def counting(:state_timeout, :stop, %Data{}) do
    :stop
  end

  defp now() do
    :erlang.monotonic_time(:millisecond)
  end
end
