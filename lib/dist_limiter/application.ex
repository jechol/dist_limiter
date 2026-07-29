defmodule DistLimiter.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    children = [
      %{
        id: {:pg, DistLimiter},
        start: {:pg, :start_link, [DistLimiter]}
      },
      {DynamicSupervisor, strategy: :one_for_one, name: DistLimiter.DynamicSupervisor},
      DistLimiter.Waiter
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: __MODULE__)
  end
end
