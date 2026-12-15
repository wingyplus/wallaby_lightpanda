defmodule Mix.Tasks.Lightpanda.Install do
  @shortdoc "Downloads the Lightpanda browser"

  @moduledoc """
  Downloads the Lightpanda browser binary used by `WallabyLightpanda`.

      $ mix lightpanda.install
      $ mix lightpanda.install --if-missing

  The binary is written to `_build/lightpanda/<version>/lightpanda`, replacing
  any binary already there.

  ## Options

    * `--if-missing` - download only when no binary is found: nothing is
      downloaded when `WallabyLightpanda.Installer.find_binary/1` finds one
      (configured with `config :wallaby, :lightpanda, path: ...`,
      `LIGHTPANDA_PATH`, already installed, or `lightpanda` in `PATH`).
      Defaults to `false`.
    * `--version` - the Lightpanda release to install (defaults to the
      `:version` configured under `config :wallaby, :lightpanda`, or
      #{inspect(WallabyLightpanda.Installer.default_version())})
  """

  use Mix.Task

  alias WallabyLightpanda.Installer

  @switches [if_missing: :boolean, version: :string]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    Mix.Task.run("loadconfig")

    config =
      case opts[:version] do
        nil -> Installer.config()
        version -> Keyword.put(Installer.config(), :version, version)
      end

    if_missing? = Keyword.get(opts, :if_missing, false)

    case {if_missing?, Installer.find_binary(config)} do
      {true, {:ok, path}} ->
        Mix.shell().info("Lightpanda is already installed at #{path}")

      _ ->
        install(config)
    end
  end

  defp install(config) do
    Mix.shell().info("Downloading Lightpanda #{Installer.version(config)}...")

    case Installer.install(config, force: true) do
      {:ok, path} ->
        Mix.shell().info("Lightpanda installed at #{path}")

      {:error, reason} ->
        Mix.raise("Could not install Lightpanda: #{inspect(reason)}")
    end
  end
end
