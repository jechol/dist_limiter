defmodule DistLimiter.MixProject do
  use Mix.Project

  def project do
    [
      app: :dist_limiter,
      version: "0.2.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      package: package(),
      description: "Distributed Rate Limiter",
      source_url: "https://github.com/jechol/dist_limiter",
      docs: docs()
    ]
  end

  def application do
    [
      mod: {DistLimiter.Application, []}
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
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE.md usage-rules.md),
      licenses: ["MIT"],
      links: %{"GitHub" => "https://github.com/jechol/dist_limiter"},
      maintainers: ["Jechol Lee(mr.jechol@gmail.com)"]
    ]
  end

  defp docs() do
    [
      main: "readme",
      name: "dist_limiter",
      canonical: "http://hexdocs.pm/dist_limiter",
      source_url: "https://github.com/jechol/dist_limiter",
      extras: [
        "README.md",
        "usage-rules.md"
      ]
    ]
  end
end
