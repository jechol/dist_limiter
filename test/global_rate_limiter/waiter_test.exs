defmodule GlobalRateLimiter.WaiterTest do
  use ExUnit.Case, async: false

  setup context do
    Cluster.ensure_other_node_started()
    {:ok, resource: {context.test, make_ref()}}
  end

  test "consumes immediately when capacity is available", %{resource: resource} do
    assert GlobalRateLimiter.consume(resource, {1_000, 2}, 1, :infinity) == {:ok, 1}
  end

  test "waits for capacity and consumes it", %{resource: resource} do
    rate = {200, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    task = Task.async(fn -> GlobalRateLimiter.consume(resource, rate, 1, :infinity) end)

    assert Task.yield(task, 30) == nil
    assert Task.await(task, 1_000) == {:ok, 0}
    assert GlobalRateLimiter.remaining(resource, rate) == 0
  end

  test "returns without leaving a queued reservation after timeout", %{resource: resource} do
    rate = {5_000, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    assert GlobalRateLimiter.consume(resource, rate, 1, 50) == {:error, :timeout}
    assert pending_count() == 0
    assert GlobalRateLimiter.consume(resource, rate, 1, 0) == {:error, :timeout}
  end

  test "times out a later waiter while the queue head remains blocked", %{resource: resource} do
    rate = {5_000, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    first = spawn(fn -> GlobalRateLimiter.consume(resource, rate, 1, :infinity) end)
    assert_eventually(fn -> pending_count() == 1 end)

    assert GlobalRateLimiter.consume(resource, rate, 1, 50) == {:error, :timeout}
    assert pending_count() == 1

    Process.exit(first, :kill)
    assert_eventually(fn -> pending_count() == 0 end)
  end

  test "rejects a count that can never fit", %{resource: resource} do
    assert GlobalRateLimiter.consume(resource, {100, 1}, 2, :infinity) ==
             {:error, :count_exceeds_limit}
  end

  test "removes a waiter when its calling process exits", %{resource: resource} do
    rate = {5_000, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    parent = self()

    caller =
      spawn(fn ->
        send(parent, {:caller_ready, self()})
        GlobalRateLimiter.consume(resource, rate, 1, :infinity)
      end)

    assert_receive {:caller_ready, ^caller}
    assert_eventually(fn -> pending_count() == 1 end)

    assert {:monitors, monitors} =
             Process.info(Process.whereis(GlobalRateLimiter.Waiter), :monitors)

    assert {:process, caller} in monitors

    caller_ref = Process.monitor(caller)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^caller_ref, :process, ^caller, :killed}

    assert_eventually(fn -> pending_count() == 0 end)
    assert GlobalRateLimiter.remaining(resource, rate) == 0

    assert {:monitors, monitors} =
             Process.info(Process.whereis(GlobalRateLimiter.Waiter), :monitors)

    refute {:process, caller} in monitors
  end

  test "serves local waiters in FIFO order", %{resource: resource} do
    rate = {150, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    start_waiter(self(), :first, resource, rate)
    assert_eventually(fn -> pending_count() == 1 end)

    start_waiter(self(), :second, resource, rate)
    assert_eventually(fn -> pending_count() == 2 end)

    assert_receive {:wait_finished, :first, {:ok, 0}}, 1_000
    assert_receive {:wait_finished, :second, {:ok, 0}}, 1_000
  end

  test "waits for capacity consumed on another node", %{resource: resource} do
    rate = {200, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    request =
      :erpc.send_request(
        Cluster.other_node(),
        GlobalRateLimiter,
        :consume,
        [resource, rate, 1, 1_000]
      )

    assert :erpc.receive_response(request) == {:ok, 0}
    assert GlobalRateLimiter.remaining(resource, rate) == 0
  end

  defp start_waiter(parent, name, resource, rate) do
    spawn(fn ->
      result = GlobalRateLimiter.consume(resource, rate, 1, :infinity)
      send(parent, {:wait_finished, name, result})
    end)
  end

  defp pending_count do
    GlobalRateLimiter.Waiter
    |> :sys.get_state()
    |> Map.fetch!(:groups)
    |> Enum.reduce(0, fn {_group, queue}, total -> total + :queue.len(queue) end)
  end

  defp assert_eventually(fun, attempts \\ 100)

  defp assert_eventually(fun, attempts) when attempts > 0 do
    if fun.() do
      :ok
    else
      Process.sleep(10)
      assert_eventually(fun, attempts - 1)
    end
  end

  defp assert_eventually(_fun, 0), do: flunk("condition did not become true")
end
