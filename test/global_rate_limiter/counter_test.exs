defmodule GlobalRateLimiter.CounterTest do
  use ExUnit.Case, async: false

  alias GlobalRateLimiter.Counter
  alias GlobalRateLimiter.Limit

  setup context do
    {:ok, resource: {context.test, make_ref()}}
  end

  test "increments synchronously", %{resource: resource} do
    pid = start_counter(resource, 200)

    assert :ok = Counter.increment(pid, 1)
    assert :ok = Counter.increment(pid, 2)
    assert {3, expirations} = Counter.snapshot(pid, 200)
    assert Enum.sum_by(expirations, &elem(&1, 1)) == 3
  end

  test "increment resets the expiration timer", %{resource: resource} do
    window = 200
    pid = start_counter(resource, window)
    Process.sleep(100)

    assert :ok = Counter.increment(pid, 1)
    ref = Process.monitor(pid)

    refute_receive {:DOWN, ^ref, :process, ^pid, _reason}, 150
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 150
  end

  test "stops after the window elapses", %{resource: resource} do
    pid = start_counter(resource, 100)
    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 250
    assert Counter.snapshot(pid, 100) == {0, []}
  end

  test "returns zero for a dead local process" do
    pid = spawn(fn -> :ok end)
    assert_process_stops(pid)

    assert Counter.snapshot(pid, 100) == {0, []}
  end

  test "returns zero for a dead remote process" do
    Cluster.ensure_other_node_started()
    pid = Cluster.rpc_other_node(Kernel, :spawn, [Process, :sleep, [0]])
    assert_process_stops(pid)

    assert Counter.snapshot(pid, 100) == {0, []}
  end

  defp start_counter(resource, window) do
    limit = Limit.new(resource, window: window, limit: 10)
    {:ok, pid} = Counter.start_link({limit, 0})
    pid
  end

  defp assert_process_stops(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}
    assert reason in [:normal, :noproc]
  end
end
