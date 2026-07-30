defmodule GlobalRateLimiter.Waiter do
  @moduledoc false
  use GenServer, restart: :temporary

  alias GlobalRateLimiter.Limit

  @registry GlobalRateLimiter.Registry

  def wait(limit, count, timeout) do
    do_wait(limit, count, deadline(timeout))
  end

  # The waiter stops as soon as its queue empties, so a call can race with a
  # normal exit. The caller retries against the original deadline until a
  # waiter accepts the call and replies.
  defp do_wait(limit, count, deadline) do
    waiter =
      case Registry.lookup(@registry, limit) do
        [{pid, _value}] -> pid
        [] -> start_waiter(limit)
      end

    try do
      GenServer.call(waiter, {:wait, count, remaining_timeout(deadline)}, :infinity)
    catch
      :exit, {:noproc, _} -> do_wait(limit, count, deadline)
      :exit, {:normal, _} -> do_wait(limit, count, deadline)
    end
  end

  def start_link(limit) do
    GenServer.start_link(__MODULE__, limit, name: {:via, Registry, {@registry, limit}})
  end

  defp start_waiter(limit) do
    case DynamicSupervisor.start_child(GlobalRateLimiter.DynamicSupervisor, {__MODULE__, limit}) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end

  @impl true
  def init(limit) do
    {:ok, %{limit: limit, queue: :queue.new(), timer: nil}}
  end

  @impl true
  def handle_call({:wait, count, timeout}, from, state) do
    if :queue.is_empty(state.queue) do
      attempt_first_wait(state, count, timeout, from)
    else
      enqueue_behind_waiters(state, count, timeout, from)
    end
  end

  @impl true
  def handle_info({:process_queue, token}, state) do
    case state.timer do
      {_timer, ^token} -> process_queue(%{state | timer: nil})
      _stale_or_cancelled -> {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    queue =
      state.queue
      |> :queue.to_list()
      |> Enum.reject(&(&1.monitor == monitor))
      |> :queue.from_list()

    continue_or_stop(%{state | queue: queue}, 0)
  end

  defp attempt_first_wait(state, count, timeout, from) do
    case GlobalRateLimiter.attempt_consume(state.limit, count) do
      {:ok, remaining} ->
        {:stop, :normal, {:ok, remaining}, state}

      {:error, :count_exceeds_limit} ->
        {:stop, :normal, {:error, :count_exceeds_limit}, state}

      {:wait, _retry_after} when timeout == 0 ->
        {:stop, :normal, {:error, :timeout}, state}

      {:wait, retry_after} ->
        delay = if timeout == :infinity, do: retry_after, else: min(retry_after, timeout)
        state = state |> enqueue(count, timeout, from) |> schedule(delay)
        {:noreply, state}
    end
  end

  defp enqueue_behind_waiters(%{limit: %Limit{limit: max_count}} = state, count, timeout, from) do
    cond do
      count > max_count ->
        {:reply, {:error, :count_exceeds_limit}, state}

      timeout == 0 ->
        {:reply, {:error, :timeout}, state}

      true ->
        state = state |> enqueue(count, timeout, from) |> schedule(0)
        {:noreply, state}
    end
  end

  defp process_queue(state) do
    state = expire_waiters(state)

    case :queue.out(state.queue) do
      {:empty, _queue} ->
        {:stop, :normal, state}

      {{:value, waiter}, rest} ->
        if Process.alive?(elem(waiter.from, 0)) do
          consume_or_reschedule(state, waiter, rest)
        else
          state
          |> finish_waiter(waiter, rest)
          |> process_queue()
        end
    end
  end

  defp consume_or_reschedule(state, waiter, rest) do
    case GlobalRateLimiter.attempt_consume(state.limit, waiter.count) do
      {:ok, remaining} ->
        GenServer.reply(waiter.from, {:ok, remaining})

        state
        |> finish_waiter(waiter, rest)
        |> process_queue()

      {:error, :count_exceeds_limit} ->
        GenServer.reply(waiter.from, {:error, :count_exceeds_limit})

        state
        |> finish_waiter(waiter, rest)
        |> process_queue()

      {:wait, retry_after} ->
        delay =
          case earliest_deadline(state.queue) do
            :infinity -> retry_after
            deadline -> min(retry_after, deadline)
          end

        {:noreply, schedule(state, delay)}
    end
  end

  defp expire_waiters(state) do
    now = now()

    queue =
      state.queue
      |> :queue.to_list()
      |> Enum.reject(fn waiter ->
        if expired?(waiter.deadline, now) do
          Process.demonitor(waiter.monitor, [:flush])
          GenServer.reply(waiter.from, {:error, :timeout})
          true
        else
          false
        end
      end)
      |> :queue.from_list()

    %{state | queue: queue}
  end

  defp enqueue(state, count, timeout, from) do
    {pid, _tag} = from

    waiter = %{
      count: count,
      deadline: deadline(timeout),
      from: from,
      monitor: Process.monitor(pid)
    }

    %{state | queue: :queue.in(waiter, state.queue)}
  end

  defp finish_waiter(state, waiter, rest) do
    Process.demonitor(waiter.monitor, [:flush])
    %{state | queue: rest}
  end

  defp continue_or_stop(state, delay) do
    if :queue.is_empty(state.queue) do
      {:stop, :normal, state}
    else
      {:noreply, schedule(state, delay)}
    end
  end

  defp schedule(state, delay) do
    state = cancel_timer(state)
    token = make_ref()
    timer = Process.send_after(self(), {:process_queue, token}, delay)
    %{state | timer: {timer, token}}
  end

  defp cancel_timer(%{timer: nil} = state), do: state

  defp cancel_timer(%{timer: {timer, _token}} = state) do
    Process.cancel_timer(timer)
    %{state | timer: nil}
  end

  defp earliest_deadline(queue) do
    now = now()

    queue
    |> :queue.to_list()
    |> Enum.reduce(:infinity, fn
      %{deadline: :infinity}, earliest -> earliest
      %{deadline: deadline}, :infinity -> max(deadline - now, 0)
      %{deadline: deadline}, earliest -> min(max(deadline - now, 0), earliest)
    end)
  end

  defp remaining_timeout(:infinity), do: :infinity
  defp remaining_timeout(deadline), do: max(deadline - now(), 0)

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: now() + timeout

  defp expired?(:infinity, _now), do: false
  defp expired?(deadline, now), do: now >= deadline

  defp now, do: :erlang.monotonic_time(:millisecond)
end
