defmodule Mix.Tasks.Lightpanda.Install do
  @shortdoc "Downloads the Lightpanda browser if it is missing"

  @moduledoc """
  Downloads the Lightpanda browser binary used by `WallabyLightpanda`.

      $ mix lightpanda.install

  The binary is written to `_build/lightpanda/<version>/lightpanda`. Nothing
  is downloaded when it is already there, or when a binary is configured with
  `config :wallaby, :lightpanda, path: ...` or `LIGHTPANDA_PATH`.

  ## Options

    * `--force` - download again even if the binary exists
    * `--version` - the Lightpanda release to install (defaults to the
      `:version` configured under `config :wallaby, :lightpanda`, or
      #{inspect(WallabyLightpanda.Installer.default_version())})
    * `--if-missing` - accepted for compatibility; this is the default
  """

  use Mix.Task

  alias WallabyLightpanda.Installer

  @switches [force: :boolean, version: :string, if_missing: :boolean]

  @impl Mix.Task
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    Mix.Task.run("loadconfig")

    if version = opts[:version] do
      config = Application.get_env(:wallaby, :lightpanda, [])
      Application.put_env(:wallaby, :lightpanda, Keyword.put(config, :version, version))
    end

    force? = Keyword.get(opts, :force, false)

    case {force?, configured_binary()} do
      {false, {:ok, path}} ->
        Mix.shell().info("Lightpanda is already installed at #{path}")

      _ ->
        install(force?)
    end
  end

  # A binary the user pointed to explicitly, or one installed earlier.
  defp configured_binary do
    explicit =
      Application.get_env(:wallaby, :lightpanda, [])[:path] || System.get_env("LIGHTPANDA_PATH")

    cond do
      explicit && File.exists?(explicit) -> {:ok, explicit}
      File.exists?(Installer.install_path()) -> {:ok, Installer.install_path()}
      true -> :error
    end
  end

  defp install(force?) do
    Mix.shell().info("Downloading Lightpanda #{Installer.version()}...")

    case Installer.install(force: force?) do
      {:ok, path} ->
        Mix.shell().info("Lightpanda installed at #{path}")

      {:error, reason} ->
        Mix.raise("Could not install Lightpanda: #{inspect(reason)}")
    end
  end
end
