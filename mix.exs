defmodule WallabyLightpanda.MixProject do
  use Mix.Project

  @version "0.1.0"

  def project do
    [
      app: :wallaby_lightpanda,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_paths: ["test", "integration_test/lightpanda"],
      description: "A Wallaby driver for the Lightpanda headless browser",
      docs: [main: "WallabyLightpanda", extras: ["README.md"]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets, :ssl, :public_key, :crypto]
    ]
  end

  defp deps do
    [
      {:wallaby, "~> 0.31"},
      {:mint_web_socket, "~> 1.0"},
      {:jason, "~> 1.4"},
      # LiveView integration tests.
      {:phoenix, "~> 1.8", only: :test},
      {:phoenix_live_view, "~> 1.1", only: :test},
      {:bandit, "~> 1.5", only: :test}
    ]
  end
end
