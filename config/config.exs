import Config

if config_env() == :test do
  config :wallaby, driver: WallabyLightpanda

  # Quiet request logging from the LiveView test app.
  config :phoenix, :logger, false
end
