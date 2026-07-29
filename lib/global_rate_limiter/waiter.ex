defmodule GlobalRateLimiter.Waiter do
  @moduledoc false
  use GenServer

  @name __MODULE__

  def start_link(_options) do
    GenServer.start_link(__MODULE__, :ok, name: @name)
  end

  def wait(resource, rate, count, timeout) do
    GenServer.call(@name, {:wait, resource, rate, count, timeout}, :infinity)
  end

  @impl true
  def init(:ok) do
    {:ok, %{groups: %{}, monitors: %{}, timers: %{}}}
  end

  @impl true
  def handle_call({:wait, resource, rate, count, timeout}, from, state) do
    group = {resource, rate}

    queue = Map.get(state.groups, group, :queue.new())

    if :queue.is_empty(queue) do
      start_or_enqueue_wait(state, group, resource, rate, count, timeout, from)
    else
      enqueue_behind_waiters(state, group, queue, count, timeout, from)
    end
  end

  @impl true
  def handle_info({:process_group, group, token}, state) do
    case Map.get(state.timers, group) do
      {_timer, ^token} ->
        state = %{state | timers: Map.delete(state.timers, group)}
        {:noreply, process_group(state, group)}

      _stale_or_cancelled ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, monitor) do
      {nil, _monitors} ->
        {:noreply, state}

      {group, monitors} ->
        queue =
          state.groups
          |> Map.fetch!(group)
          |> :queue.to_list()
          |> Enum.reject(&(&1.monitor == monitor))
          |> :queue.from_list()

        state =
          state
          |> Map.put(:monitors, monitors)
          |> put_queue(group, queue)
          |> schedule(group, 0)

        {:noreply, state}
    end
  end

  defp start_or_enqueue_wait(state, group, resource, rate, count, timeout, from) do
    case GlobalRateLimiter.attempt_consume(resource, rate, count) do
      {:ok, remaining} ->
        {:reply, {:ok, remaining}, state}

      {:error, :count_exceeds_limit} ->
        {:reply, {:error, :count_exceeds_limit}, state}

      {:wait, _retry_after} when timeout == 0 ->
        {:reply, {:error, :timeout}, state}

      {:wait, retry_after} ->
        delay = if timeout == :infinity, do: retry_after, else: min(retry_after, timeout)

        state =
          state
          |> enqueue(group, count, timeout, from)
          |> schedule(group, delay)

        {:noreply, state}
    end
  end

  defp enqueue_behind_waiters(
         state,
         {_resource, {_window, limit}} = group,
         queue,
         count,
         timeout,
         from
       ) do
    cond do
      count > limit ->
        {:reply, {:error, :count_exceeds_limit}, state}

      timeout == 0 ->
        {:reply, {:error, :timeout}, state}

      true ->
        state =
          state
          |> enqueue(group, queue, count, timeout, from)
          |> schedule(group, 0)

        {:noreply, state}
    end
  end

  defp enqueue(state, group, count, timeout, from) do
    queue = Map.get(state.groups, group, :queue.new())
    enqueue(state, group, queue, count, timeout, from)
  end

  defp enqueue(state, group, queue, count, timeout, from) do
    {pid, _tag} = from
    monitor = Process.monitor(pid)

    waiter = %{
      count: count,
      deadline: deadline(timeout),
      from: from,
      monitor: monitor
    }

    %{
      state
      | groups: Map.put(state.groups, group, :queue.in(waiter, queue)),
        monitors: Map.put(state.monitors, monitor, group)
    }
  end

  defp process_group(state, group) do
    {queue, state} =
      state.groups
      |> Map.get(group, :queue.new())
      |> expire_waiters(state)

    state = put_queue(state, group, queue)

    case :queue.out(queue) do
      {:empty, _queue} ->
        state

      {{:value, waiter}, rest} ->
        if Process.alive?(elem(waiter.from, 0)) do
          consume_or_reschedule(state, group, queue, rest, waiter)
        else
          state
          |> finish_waiter(group, waiter, rest)
          |> process_group(group)
        end
    end
  end

  defp consume_or_reschedule(state, {resource, rate} = group, queue, rest, waiter) do
    case GlobalRateLimiter.attempt_consume(resource, rate, waiter.count) do
      {:ok, remaining} ->
        GenServer.reply(waiter.from, {:ok, remaining})

        state
        |> finish_waiter(group, waiter, rest)
        |> process_group(group)

      {:error, :count_exceeds_limit} ->
        GenServer.reply(waiter.from, {:error, :count_exceeds_limit})

        state
        |> finish_waiter(group, waiter, rest)
        |> process_group(group)

      {:wait, retry_after} ->
        delay =
          case earliest_deadline(queue) do
            :infinity -> retry_after
            deadline -> min(retry_after, deadline)
          end

        schedule(state, group, delay)
    end
  end

  defp expire_waiters(queue, state) do
    now = now()

    {waiters, state} =
      queue
      |> :queue.to_list()
      |> Enum.reduce({[], state}, fn waiter, {waiters, state} ->
        if expired?(waiter.deadline, now) do
          GenServer.reply(waiter.from, {:error, :timeout})
          {waiters, remove_monitor(state, waiter.monitor)}
        else
          {[waiter | waiters], state}
        end
      end)

    {waiters |> Enum.reverse() |> :queue.from_list(), state}
  end

  defp finish_waiter(state, group, waiter, queue) do
    state
    |> remove_monitor(waiter.monitor)
    |> put_queue(group, queue)
  end

  defp remove_monitor(state, monitor) do
    Process.demonitor(monitor, [:flush])
    %{state | monitors: Map.delete(state.monitors, monitor)}
  end

  defp put_queue(state, group, queue) do
    if :queue.is_empty(queue) do
      %{state | groups: Map.delete(state.groups, group)}
    else
      %{state | groups: Map.put(state.groups, group, queue)}
    end
  end

  defp schedule(state, group, delay) do
    state = cancel_timer(state, group)

    if Map.has_key?(state.groups, group) do
      token = make_ref()
      timer = Process.send_after(self(), {:process_group, group, token}, delay)
      %{state | timers: Map.put(state.timers, group, {timer, token})}
    else
      state
    end
  end

  defp cancel_timer(state, group) do
    case Map.pop(state.timers, group) do
      {nil, _timers} ->
        state

      {{timer, _token}, timers} ->
        Process.cancel_timer(timer)
        %{state | timers: timers}
    end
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

  defp deadline(:infinity), do: :infinity
  defp deadline(timeout), do: now() + timeout

  defp expired?(:infinity, _now), do: false
  defp expired?(deadline, now), do: now >= deadline

  defp now, do: :erlang.monotonic_time(:millisecond)
end
