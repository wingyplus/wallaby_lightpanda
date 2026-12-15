defmodule WallabyLightpanda.Server do
  @moduledoc false
  # Owns one `lightpanda serve` (CDP) OS process.
  #
  # The process is started through Wallaby's `run_command.sh` wrapper, which
  # kills Lightpanda when the port (and therefore the BEAM) goes away.

  use GenServer, restart: :temporary

  require Logger

  @default_startup_timeout 10_000

  defstruct [:port, :os_pid, :base_url, :binary]

  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, __MODULE__),
      start: {__MODULE__, :start_link, [Keyword.delete(opts, :id)]},
      restart: Keyword.get(opts, :restart, :permanent)
    }
  end

  @doc "Returns the HTTP base url of the CDP server, e.g. `http://127.0.0.1:1234/`."
  def base_url(server), do: GenServer.call(server, :base_url, :infinity)

  @doc "Returns the CDP WebSocket url."
  def ws_url(server) do
    "http" <> rest = base_url(server)
    "ws" <> rest
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    binary = Keyword.fetch!(opts, :binary)
    port_number = Keyword.get_lazy(opts, :port, &find_available_port/0)
    timeout = Keyword.get(opts, :startup_timeout, @default_startup_timeout)
    args = Keyword.get(opts, :args, [])

    argv =
      [
        "serve",
        "--host",
        "127.0.0.1",
        "--port",
        to_string(port_number),
        "--cdp-max-connections",
        to_string(Keyword.get(opts, :max_connections, 256))
      ] ++ args

    port =
      Port.open(
        {:spawn_executable, wrapper_script()},
        [:binary, :stream, :use_stdio, :stderr_to_stdout, :exit_status, args: [binary | argv]]
      )

    os_pid = port |> Port.info() |> Keyword.fetch!(:os_pid)
    base_url = "http://127.0.0.1:#{port_number}/"

    case wait_until_ready(base_url, port, timeout) do
      :ok ->
        {:ok, %__MODULE__{port: port, os_pid: os_pid, base_url: base_url, binary: binary}}

      {:error, reason} ->
        close_port(port, os_pid)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:base_url, _from, state), do: {:reply, state.base_url, state}

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    Logger.debug(["[lightpanda] ", data])
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    {:stop, {:lightpanda_exited, status}, %{state | port: nil}}
  end

  def handle_info({:EXIT, port, _reason}, %{port: port} = state) do
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: port, os_pid: os_pid}) do
    close_port(port, os_pid)
  end

  defp close_port(nil, _os_pid), do: :ok

  defp close_port(port, _os_pid) do
    # Closing stdin makes the wrapper script SIGKILL lightpanda.
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    :ok
  end

  defp wait_until_ready(base_url, port, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until_ready(base_url, port, deadline, [])
  end

  defp do_wait_until_ready(base_url, port, deadline, output) do
    receive do
      {^port, {:data, data}} ->
        do_wait_until_ready(base_url, port, deadline, [output, data])

      {^port, {:exit_status, status}} ->
        {:error, {:lightpanda_exited, status, IO.iodata_to_binary(output)}}
    after
      0 ->
        case HTTPoison.get(base_url <> "json/version", [], recv_timeout: 1_000) do
          {:ok, %HTTPoison.Response{status_code: 200}} ->
            :ok

          _ ->
            retry(base_url, port, deadline, output)
        end
    end
  end

  defp retry(base_url, port, deadline, output) do
    if System.monotonic_time(:millisecond) > deadline do
      {:error, {:lightpanda_not_ready, IO.iodata_to_binary(output)}}
    else
      Process.sleep(25)
      do_wait_until_ready(base_url, port, deadline, output)
    end
  end

  defp wrapper_script do
    Application.app_dir(:wallaby, "priv/run_command.sh")
  end

  defp find_available_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)
    port
  end
end
