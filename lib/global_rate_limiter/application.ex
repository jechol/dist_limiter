defmodule GlobalRateLimiter.Application do
  @moduledoc false
  use Application

  def start(_type, _args) do
    children = [
      %{
        id: {:pg, GlobalRateLimiter},
        start: {:pg, :start_link, [GlobalRateLimiter]}
      },
      {Registry, keys: :unique, name: GlobalRateLimiter.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: GlobalRateLimiter.DynamicSupervisor}
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: __MODULE__)
  end
end
