defmodule GlobalRateLimiterTest do
  use ExUnit.Case, async: false
  doctest GlobalRateLimiter

  setup context do
    Cluster.ensure_other_node_started()
    {:ok, resource: {context.test, make_ref()}}
  end

  test "shares consumption across nodes", %{resource: resource} do
    rate = {250, 2}

    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 1}
    assert remote_call(GlobalRateLimiter, :try_consume, [resource, rate, 1]) == {:ok, 0}

    assert GlobalRateLimiter.remaining(resource, rate) == 0
    assert remote_call(GlobalRateLimiter, :remaining, [resource, rate]) == 0

    assert {:error, {:rate_limited, retry_after}} =
             GlobalRateLimiter.try_consume(resource, rate, 1)

    assert retry_after > 0

    members = :pg.get_members(GlobalRateLimiter, group(resource, rate))
    assert length(members) == 2
    assert_processes_stop(members, 500)

    assert GlobalRateLimiter.remaining(resource, rate) == 2
    assert :pg.get_members(GlobalRateLimiter, group(resource, rate)) == []
    assert :pg.get_local_members(GlobalRateLimiter, group(resource, rate)) == []
  end

  test "serializes concurrent consumption on one node", %{resource: resource} do
    rate = {5_000, 1}
    parent = self()

    tasks =
      for _ <- 1..20 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :try_consume -> GlobalRateLimiter.try_consume(resource, rate, 1)
          end
        end)
      end

    task_pids =
      for _ <- tasks do
        assert_receive {:ready, pid}
        pid
      end

    Enum.each(task_pids, &send(&1, :try_consume))
    results = Enum.map(tasks, &Task.await/1)

    assert Enum.count(results, &(&1 == {:ok, 0})) == 1
    assert Enum.count(results, &match?({:error, {:rate_limited, _retry_after}}, &1)) == 19
  end

  test "serializes consumption across nodes", %{resource: resource} do
    rate = {5_000, 1}

    request_id =
      :erpc.send_request(Cluster.other_node(), GlobalRateLimiter, :try_consume, [
        resource,
        rate,
        1
      ])

    local_result = GlobalRateLimiter.try_consume(resource, rate, 1)
    remote_result = :erpc.receive_response(request_id)

    assert Enum.count([local_result, remote_result], &(&1 == {:ok, 0})) == 1

    assert Enum.count(
             [local_result, remote_result],
             &match?({:error, {:rate_limited, _retry_after}}, &1)
           ) == 1
  end

  test "isolates different rates for the same resource", %{resource: resource} do
    short_rate = {500, 1}
    long_rate = {1_000, 2}

    assert GlobalRateLimiter.try_consume(resource, short_rate, 1) == {:ok, 0}
    assert GlobalRateLimiter.try_consume(resource, long_rate, 1) == {:ok, 1}

    assert GlobalRateLimiter.remaining(resource, short_rate) == 0
    assert GlobalRateLimiter.remaining(resource, long_rate) == 1
  end

  test "supports a zero limit", %{resource: resource} do
    assert GlobalRateLimiter.remaining(resource, {100, 0}) == 0

    assert GlobalRateLimiter.try_consume(resource, {100, 0}, 1) ==
             {:error, :count_exceeds_limit}

    assert GlobalRateLimiter.consume(resource, {100, 0}, 1, :infinity) ==
             {:error, :count_exceeds_limit}
  end

  test "distinguishes impossible counts from temporary rate limiting", %{resource: resource} do
    rate = {5_000, 2}

    assert GlobalRateLimiter.try_consume(resource, rate, 3) ==
             {:error, :count_exceeds_limit}

    assert GlobalRateLimiter.try_consume(resource, rate, 2) == {:ok, 0}

    assert {:error, {:rate_limited, retry_after}} =
             GlobalRateLimiter.try_consume(resource, rate, 1)

    assert retry_after > 0
  end

  test "rejects invalid rates and counts", %{resource: resource} do
    assert_raise ArgumentError, fn -> GlobalRateLimiter.try_consume(resource, {0, 1}, 1) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.try_consume(resource, {100, -1}, 1) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.try_consume(resource, {100, 1}, 0) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.remaining(resource, {-1, 1}) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.consume(resource, {100, 1}, 1, -1) end
  end

  test "restarts counters with the pg scope", %{resource: resource} do
    rate = {5_000, 1}
    assert GlobalRateLimiter.try_consume(resource, rate, 1) == {:ok, 0}

    pg = Process.whereis(GlobalRateLimiter)
    dynamic_supervisor = Process.whereis(GlobalRateLimiter.DynamicSupervisor)
    waiter = Process.whereis(GlobalRateLimiter.Waiter)
    pg_ref = Process.monitor(pg)
    supervisor_ref = Process.monitor(dynamic_supervisor)
    waiter_ref = Process.monitor(waiter)

    Process.exit(pg, :kill)

    assert_receive {:DOWN, ^pg_ref, :process, ^pg, :killed}

    assert_receive {:DOWN, ^supervisor_ref, :process, ^dynamic_supervisor, _reason}
    assert_receive {:DOWN, ^waiter_ref, :process, ^waiter, _reason}

    assert_eventually(fn ->
      Process.whereis(GlobalRateLimiter) not in [nil, pg] and
        Process.whereis(GlobalRateLimiter.DynamicSupervisor) not in [nil, dynamic_supervisor] and
        Process.whereis(GlobalRateLimiter.Waiter) not in [nil, waiter]
    end)

    assert GlobalRateLimiter.remaining(resource, rate) == 1
  end

  defp remote_call(module, function, arguments) do
    Cluster.rpc_other_node(module, function, arguments)
  end

  defp group(resource, rate), do: {resource, rate}

  defp assert_processes_stop(pids, timeout) do
    refs = Enum.map(pids, &Process.monitor/1)

    Enum.zip(pids, refs)
    |> Enum.each(fn {pid, ref} ->
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, timeout
    end)
  end

  defp assert_eventually(fun, attempts \\ 50)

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
