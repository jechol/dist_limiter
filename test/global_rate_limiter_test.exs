defmodule GlobalRateLimiterTest do
  use ExUnit.Case, async: false
  doctest GlobalRateLimiter
  doctest GlobalRateLimiter.Limit

  alias GlobalRateLimiter.Limit

  setup context do
    Cluster.ensure_other_node_started()
    {:ok, resource: {context.test, make_ref()}}
  end

  test "shares consumption across nodes", %{resource: resource} do
    limit = Limit.new(resource, window: 250, limit: 2)

    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 1}
    assert remote_call(GlobalRateLimiter, :try_consume, [limit, 1]) == {:ok, 0}

    assert GlobalRateLimiter.remaining(limit) == 0
    assert remote_call(GlobalRateLimiter, :remaining, [limit]) == 0

    assert {:error, {:rate_limited, retry_after}} = GlobalRateLimiter.try_consume(limit, 1)
    assert retry_after > 0

    members = :pg.get_members(GlobalRateLimiter, limit)
    assert length(members) == 2
    assert_processes_stop(members, 500)

    assert GlobalRateLimiter.remaining(limit) == 2
    assert :pg.get_members(GlobalRateLimiter, limit) == []
    assert :pg.get_local_members(GlobalRateLimiter, limit) == []
  end

  test "serializes concurrent consumption on one node", %{resource: resource} do
    limit = Limit.new(resource, window: 5_000, limit: 1)
    parent = self()

    tasks =
      for _ <- 1..20 do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :try_consume -> GlobalRateLimiter.try_consume(limit, 1)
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
    limit = Limit.new(resource, window: 5_000, limit: 1)

    request_id =
      :erpc.send_request(Cluster.other_node(), GlobalRateLimiter, :try_consume, [limit, 1])

    local_result = GlobalRateLimiter.try_consume(limit, 1)
    remote_result = :erpc.receive_response(request_id)

    assert Enum.count([local_result, remote_result], &(&1 == {:ok, 0})) == 1

    assert Enum.count(
             [local_result, remote_result],
             &match?({:error, {:rate_limited, _retry_after}}, &1)
           ) == 1
  end

  test "isolates different rates for the same resource", %{resource: resource} do
    short_limit = Limit.new(resource, window: 500, limit: 1)
    long_limit = Limit.new(resource, window: 1_000, limit: 2)

    assert GlobalRateLimiter.try_consume(short_limit, 1) == {:ok, 0}
    assert GlobalRateLimiter.try_consume(long_limit, 1) == {:ok, 1}

    assert GlobalRateLimiter.remaining(short_limit) == 0
    assert GlobalRateLimiter.remaining(long_limit) == 1
  end

  test "supports a zero limit", %{resource: resource} do
    limit = Limit.new(resource, window: 100, limit: 0)

    assert GlobalRateLimiter.remaining(limit) == 0
    assert GlobalRateLimiter.try_consume(limit, 1) == {:error, :count_exceeds_limit}
    assert GlobalRateLimiter.consume(limit, 1, :infinity) == {:error, :count_exceeds_limit}
  end

  test "distinguishes impossible counts from temporary rate limiting", %{resource: resource} do
    limit = Limit.new(resource, window: 5_000, limit: 2)

    assert GlobalRateLimiter.try_consume(limit, 3) == {:error, :count_exceeds_limit}
    assert GlobalRateLimiter.try_consume(limit, 2) == {:ok, 0}

    assert {:error, {:rate_limited, retry_after}} = GlobalRateLimiter.try_consume(limit, 1)
    assert retry_after > 0
  end

  test "rejects invalid limits, counts, and timeouts", %{resource: resource} do
    assert_raise ArgumentError, fn -> Limit.new(resource, window: 0, limit: 1) end
    assert_raise ArgumentError, fn -> Limit.new(resource, window: 100, limit: -1) end
    assert_raise ArgumentError, fn -> Limit.new(resource, window: :second, limit: 1) end

    limit = Limit.new(resource, window: 100, limit: 1)

    assert_raise ArgumentError, fn -> GlobalRateLimiter.try_consume(limit, 0) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.consume(limit, 1, -1) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.try_consume({resource, {100, 1}}, 1) end
    assert_raise ArgumentError, fn -> GlobalRateLimiter.remaining({resource, {100, 1}}) end
  end

  test "restarts counters with the pg scope", %{resource: resource} do
    limit = Limit.new(resource, window: 5_000, limit: 1)
    assert GlobalRateLimiter.try_consume(limit, 1) == {:ok, 0}

    pg = Process.whereis(GlobalRateLimiter)
    registry = Process.whereis(GlobalRateLimiter.Registry)
    dynamic_supervisor = Process.whereis(GlobalRateLimiter.DynamicSupervisor)
    pg_ref = Process.monitor(pg)
    registry_ref = Process.monitor(registry)
    supervisor_ref = Process.monitor(dynamic_supervisor)

    Process.exit(pg, :kill)

    assert_receive {:DOWN, ^pg_ref, :process, ^pg, :killed}

    assert_receive {:DOWN, ^registry_ref, :process, ^registry, _reason}
    assert_receive {:DOWN, ^supervisor_ref, :process, ^dynamic_supervisor, _reason}

    assert_eventually(fn ->
      Process.whereis(GlobalRateLimiter) not in [nil, pg] and
        Process.whereis(GlobalRateLimiter.Registry) not in [nil, registry] and
        Process.whereis(GlobalRateLimiter.DynamicSupervisor) not in [nil, dynamic_supervisor]
    end)

    assert GlobalRateLimiter.remaining(limit) == 1
  end

  defp remote_call(module, function, arguments) do
    Cluster.rpc_other_node(module, function, arguments)
  end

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
