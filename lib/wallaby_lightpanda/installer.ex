defmodule WallabyLightpanda.Installer do
  @moduledoc """
  Locates and downloads the Lightpanda browser binary.

  The binary is looked up in this order:

    1. `config :wallaby, :lightpanda, path: "/path/to/lightpanda"`
    2. the `LIGHTPANDA_PATH` environment variable
    3. the install directory used by `mix lightpanda.install`
       (`_build/lightpanda/<version>/lightpanda` by default)
    4. `lightpanda` in `PATH`

  ## Configuration

      config :wallaby, :lightpanda,
        version: "1.0.9",
        install_dir: "_build/lightpanda"
  """

  @default_version "1.0.9"
  @release_url "https://github.com/lightpanda-io/browser/releases/download"

  @doc false
  def default_version, do: @default_version

  @doc "The Lightpanda version that will be installed."
  def version, do: config(:version, @default_version)

  @doc "The directory binaries are installed into."
  def install_dir do
    config(:install_dir, "_build/lightpanda")
    |> Path.expand()
  end

  @doc "The path `mix lightpanda.install` writes the binary to."
  def install_path, do: Path.join([install_dir(), version(), "lightpanda"])

  @doc """
  Returns `{:ok, path}` to an executable Lightpanda binary, or `:error`.
  """
  @spec find_binary() :: {:ok, Path.t()} | :error
  def find_binary do
    [
      config(:path, nil),
      System.get_env("LIGHTPANDA_PATH"),
      install_path(),
      System.find_executable("lightpanda")
    ]
    |> Enum.find(fn path -> is_binary(path) and executable?(path) end)
    |> case do
      nil -> :error
      path -> {:ok, Path.expand(path)}
    end
  end

  @doc """
  Downloads Lightpanda into `install_path/0` unless it is already there.

  Returns `{:ok, path}` or `{:error, reason}`. Pass `force: true` to
  download again.
  """
  @spec install(keyword) :: {:ok, Path.t()} | {:error, term}
  def install(opts \\ []) do
    path = Keyword.get(opts, :path, install_path())

    if executable?(path) and not Keyword.get(opts, :force, false) do
      {:ok, path}
    else
      with {:ok, asset} <- asset_name(),
           url = Keyword.get(opts, :url, "#{@release_url}/#{version()}/#{asset}"),
           {:ok, body} <- download(url) do
        File.mkdir_p!(Path.dirname(path))
        tmp = path <> ".download"
        File.write!(tmp, body)
        File.chmod!(tmp, 0o755)
        File.rename!(tmp, path)
        {:ok, path}
      end
    end
  end

  @doc "The release asset name for the current OS and architecture."
  @spec asset_name() :: {:ok, String.t()} | {:error, term}
  def asset_name do
    arch = :erlang.system_info(:system_architecture) |> List.to_string()

    cpu =
      cond do
        arch =~ ~r/^(aarch64|arm64)/ -> "aarch64"
        arch =~ ~r/^(x86_64|amd64)/ -> "x86_64"
        true -> nil
      end

    os =
      case :os.type() do
        {:unix, :darwin} -> "macos"
        {:unix, :linux} -> "linux"
        _ -> nil
      end

    if cpu && os do
      {:ok, "lightpanda-#{cpu}-#{os}"}
    else
      {:error, {:unsupported_platform, arch}}
    end
  end

  defp download(url) do
    {:ok, _} = Application.ensure_all_started([:inets, :ssl])

    http_opts = [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [
          match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
        ]
      ],
      autoredirect: true,
      timeout: 300_000,
      connect_timeout: 30_000
    ]

    case :httpc.request(:get, {String.to_charlist(url), []}, http_opts, body_format: :binary) do
      {:ok, {{_, 200, _}, _headers, body}} -> {:ok, body}
      {:ok, {{_, status, _}, _headers, _body}} -> {:error, {:http_error, status, url}}
      {:error, reason} -> {:error, {:download_failed, reason, url}}
    end
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp config(key, default) do
    :wallaby
    |> Application.get_env(:lightpanda, [])
    |> Keyword.get(key, default)
  end
end
