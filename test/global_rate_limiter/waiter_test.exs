defmodule GlobalRateLimiter.WaiterTest do
  use ExUnit.Case, async: false

  alias GlobalRateLimiter.Limit

  @registry GlobalRateLimiter.Registry

  setup context do
    Cluster.ensure_other_node_started()
    {:ok, resource: {context.test, make_ref()}}
  end

  test "consumes immediately when capacity is available", %{resource: resource} do
    limit = Limit.new(resource, window: 1_000, limit: 2)

    assert GlobalRateLimiter.consume(limit, 1, :infinity) == {:ok, 1}
    assert_eventually(fn -> Registry.lookup(@registry, limit) == [] end)
  end

  test "waits for capacity and consumes it", %{resource: resource} do
    limit = Limit.new(resource, window: 200, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    task = Task.async(fn -> GlobalRateLimiter.consume(limit, 1, :infinity) end)

    assert Task.yield(task, 30) == nil
    assert Task.await(task, 1_000) == {:ok, 0}
    assert GlobalRateLimiter.remaining(limit) == 0
    assert_eventually(fn -> Registry.lookup(@registry, limit) == [] end)
  end

  test "returns without leaving a queued reservation after timeout", %{resource: resource} do
    limit = Limit.new(resource, window: 5_000, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    assert GlobalRateLimiter.consume(limit, 1, 50) == {:error, :timeout}
    assert pending_count() == 0
    assert GlobalRateLimiter.consume(limit, 1, 0) == {:error, :timeout}
  end

  test "times out a later waiter while the queue head remains blocked", %{resource: resource} do
    limit = Limit.new(resource, window: 5_000, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    first = spawn(fn -> GlobalRateLimiter.consume(limit, 1, :infinity) end)
    assert_eventually(fn -> pending_count() == 1 end)

    assert GlobalRateLimiter.consume(limit, 1, 50) == {:error, :timeout}
    assert pending_count() == 1

    Process.exit(first, :kill)
    assert_eventually(fn -> pending_count() == 0 end)
    assert_eventually(fn -> Registry.lookup(@registry, limit) == [] end)
  end

  test "rejects a count that can never fit", %{resource: resource} do
    limit = Limit.new(resource, window: 100, limit: 1)

    assert GlobalRateLimiter.consume(limit, 2, :infinity) == {:error, :count_exceeds_limit}
  end

  test "removes the waiter when its calling process exits", %{resource: resource} do
    limit = Limit.new(resource, window: 5_000, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    caller = spawn(fn -> GlobalRateLimiter.consume(limit, 1, :infinity) end)
    assert_eventually(fn -> pending_count() == 1 end)

    assert [{waiter, _value}] = Registry.lookup(@registry, limit)
    assert {:monitors, monitors} = Process.info(waiter, :monitors)
    assert {:process, caller} in monitors

    waiter_ref = Process.monitor(waiter)
    Process.exit(caller, :kill)

    assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, :normal}, 1_000
    assert_eventually(fn -> Registry.lookup(@registry, limit) == [] end)
    assert GlobalRateLimiter.remaining(limit) == 0
  end

  test "serves local waiters in FIFO order", %{resource: resource} do
    limit = Limit.new(resource, window: 150, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    start_waiter(self(), :first, limit)
    assert_eventually(fn -> pending_count() == 1 end)

    start_waiter(self(), :second, limit)
    assert_eventually(fn -> pending_count() == 2 end)

    assert_receive {:wait_finished, :first, {:ok, 0}}, 1_000
    assert_receive {:wait_finished, :second, {:ok, 0}}, 1_000
  end

  test "waits for capacity consumed on another node", %{resource: resource} do
    limit = Limit.new(resource, window: 200, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    request =
      :erpc.send_request(
        Cluster.other_node(),
        GlobalRateLimiter,
        :consume,
        [limit, 1, 1_000]
      )

    assert :erpc.receive_response(request) == {:ok, 0}
    assert GlobalRateLimiter.remaining(limit) == 0
  end

  defp start_waiter(parent, name, limit) do
    spawn(fn ->
      result = GlobalRateLimiter.consume(limit, 1, :infinity)
      send(parent, {:wait_finished, name, result})
    end)
  end

  defp pending_count do
    @registry
    |> Registry.select([{{:_, :"$1", :_}, [], [:"$1"]}])
    |> Enum.map(fn waiter ->
      try do
        waiter |> :sys.get_state() |> Map.fetch!(:queue) |> :queue.len()
      catch
        :exit, _reason -> 0
      end
    end)
    |> Enum.sum()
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
