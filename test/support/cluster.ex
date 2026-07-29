defmodule Cluster do
  @this_name :foo
  @other_name :bar

  def ensure_other_node_started() do
    case other_node() do
      nil -> start_other_node()
      node -> node
    end
  end

  def rpc_other_node(m, f, a) do
    :erpc.call(other_node(), m, f, a)
  end

  def other_node do
    case Node.list() do
      [] -> nil
      [other] -> other
    end
  end

  # Private

  defp start_other_node() do
    ensure_epmd_started()

    # Turn node into a distributed node
    {:ok, _pid} = Node.start(@this_name, :shortnames, 15_000)

    {:ok, _peer, node} = :peer.start(%{name: @other_name, longnames: false})
    :ok = add_code_paths(node)
    :ok = transfer_configuration(node)
    :ok = ensure_applications_started(node)
    :ok = :global.sync()
    :ok = :erpc.call(node, :global, :sync, [])
    node
  end

  defp ensure_epmd_started() do
    case :erl_epmd.names() do
      {:error, _} ->
        :os.cmd(~c"epmd -daemon")
        :ok

      {:ok, _} ->
        :ok
    end
  end

  defp add_code_paths(node) do
    :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
  end

  defp transfer_configuration(node) do
    for {app_name, _, _} <- Application.loaded_applications() do
      for {key, val} <- Application.get_all_env(app_name) do
        :ok = :erpc.call(node, Application, :put_env, [app_name, key, val])
      end
    end

    :ok
  end

  defp ensure_applications_started(node) do
    {:ok, _} = :erpc.call(node, Application, :ensure_all_started, [:mix])
    :ok = :erpc.call(node, Mix, :env, [Mix.env()])

    for {app_name, _, _} <- Application.loaded_applications() do
      {:ok, _} = :erpc.call(node, Application, :ensure_all_started, [app_name])
    end

    :ok
  end
end
