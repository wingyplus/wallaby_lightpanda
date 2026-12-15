import Config

if config_env() == :test do
  config :wallaby, driver: WallabyLightpanda
end
