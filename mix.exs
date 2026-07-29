defmodule GlobalRateLimiter.MixProject do
  use Mix.Project

  @version "0.2.0"
  @source_url "https://github.com/jechol/global_rate_limiter"

  def project do
    [
      app: :global_rate_limiter,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      description: "Cluster-wide sliding-window rate limiter",
      source_url: @source_url,
      docs: docs()
    ]
  end

  def application do
    [
      mod: {GlobalRateLimiter.Application, []}
    ]
  end

  defp deps do
    [
      {:ex_doc, "~> 0.40.3", only: :dev, runtime: false}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp package do
    [
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE.md usage-rules.md),
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      maintainers: ["Jechol Lee(mr.jechol@gmail.com)"]
    ]
  end

  defp docs() do
    [
      main: "readme",
      name: "GlobalRateLimiter",
      canonical: "https://hexdocs.pm/global_rate_limiter",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md",
        "CHANGELOG.md",
        "usage-rules.md"
      ]
    ]
  end
end
