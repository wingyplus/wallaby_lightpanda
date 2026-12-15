defmodule WallabyLightpanda.CDP.Connection do
  @moduledoc false
  # A Chrome DevTools Protocol client over a single WebSocket connection.
  #
  # Lightpanda gives every CDP connection its own browser (cookies, storage,
  # pages), so a Wallaby session maps to exactly one connection.
  #
  # Commands are sent with `command/4` and answered synchronously. Events are
  # forwarded to `handle_event/2` callbacks registered by the owner, or kept in
  # a buffer that can be drained with `take_events/2`.

  use GenServer, restart: :temporary

  @default_timeout 30_000

  defstruct [
    :conn,
    :websocket,
    :ref,
    :url,
    next_id: 1,
    pending: %{},
    events: [],
    waiters: [],
    status: :connecting,
    meta: %{},
    # session_id => MapSet of frame ids currently loading
    loading: %{},
    load_waiters: []
  ]

  # Events that are kept for the driver; everything else is dropped.
  @buffered_events ~w(
    Page.javascriptDialogOpening
    Page.loadEventFired
    Runtime.bindingCalled
    Runtime.consoleAPICalled
    Runtime.exceptionThrown
    Target.targetCreated
    Target.targetDestroyed
    Target.attachedToTarget
    Target.detachedFromTarget
  )

  ## Public API

  def start_link(opts) do
    {gen_opts, opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  @doc """
  Sends a CDP command and waits for its result.

  Options:

    * `:session_id` - the flattened target session to send the command to
    * `:timeout` - how long to wait for the response
  """
  @spec command(GenServer.server(), String.t(), map, keyword) ::
          {:ok, map} | {:error, %{code: integer, message: String.t()}} | {:error, term}
  def command(conn, method, params \\ %{}, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    session_id = Keyword.get(opts, :session_id)

    try do
      GenServer.call(conn, {:command, method, params, session_id}, timeout + 1_000)
    catch
      :exit, {:timeout, _} -> {:error, :timeout}
      :exit, {reason, _} when reason in [:noproc, :normal, :shutdown] -> {:error, :closed}
      :exit, {{:shutdown, _}, _} -> {:error, :closed}
    end
  end

  @doc """
  Removes and returns buffered events matching `fun`.
  """
  def take_events(conn, fun) do
    GenServer.call(conn, {:take_events, fun})
  catch
    :exit, _ -> []
  end

  @doc """
  Waits up to `timeout` ms for a buffered event matching `fun` (which is
  removed from the buffer). Returns `{:ok, event}` or `:timeout`.
  """
  def await_event(conn, fun, timeout) do
    GenServer.call(conn, {:await_event, fun, timeout}, timeout + 1_000)
  catch
    :exit, _ -> :timeout
  end

  @doc """
  Blocks until no frame of the given target session is loading, or until
  `timeout` ms have passed. Returns `:ok` or `:timeout`.
  """
  def wait_for_load(conn, session_id, timeout \\ 10_000) do
    GenServer.call(conn, {:wait_for_load, session_id, timeout}, timeout + 1_000)
  catch
    :exit, _ -> :timeout
  end

  @doc "Reads the per-session metadata map kept by the driver."
  def get_meta(conn) do
    GenServer.call(conn, :get_meta)
  end

  @doc "Updates the per-session metadata map kept by the driver."
  def update_meta(conn, fun) do
    GenServer.call(conn, {:update_meta, fun})
  end

  def close(conn) do
    GenServer.stop(conn, :normal, 5_000)
  catch
    :exit, _ -> :ok
  end

  ## GenServer

  @impl true
  def init(opts) do
    url = Keyword.fetch!(opts, :url)
    uri = URI.parse(url)

    # The browser lives as long as the process that started the session.
    if owner = Keyword.get(opts, :owner), do: Process.monitor(owner)
    http_scheme = if uri.scheme == "wss", do: :https, else: :http
    ws_scheme = if uri.scheme == "wss", do: :wss, else: :ws
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

    with {:ok, conn} <- Mint.HTTP.connect(http_scheme, uri.host, uri.port, protocols: [:http1]),
         {:ok, conn, ref} <- Mint.WebSocket.upgrade(ws_scheme, conn, path, []),
         {:ok, conn, websocket} <- await_upgrade(conn, ref) do
      {:ok, %__MODULE__{conn: conn, ref: ref, websocket: websocket, url: url, status: :open}}
    else
      {:error, reason} -> {:stop, reason}
      {:error, _conn, reason} -> {:stop, reason}
      {:error, _conn, reason, _responses} -> {:stop, reason}
    end
  end

  defp await_upgrade(conn, ref, acc \\ %{}) do
    receive do
      message ->
        case Mint.WebSocket.stream(conn, message) do
          {:ok, conn, responses} ->
            acc =
              Enum.reduce(responses, acc, fn
                {:status, ^ref, status}, acc -> Map.put(acc, :status, status)
                {:headers, ^ref, headers}, acc -> Map.put(acc, :headers, headers)
                {:done, ^ref}, acc -> Map.put(acc, :done, true)
                _, acc -> acc
              end)

            if acc[:done] do
              Mint.WebSocket.new(conn, ref, acc.status, acc.headers)
            else
              await_upgrade(conn, ref, acc)
            end

          {:error, conn, reason, _} ->
            {:error, conn, reason}

          :unknown ->
            await_upgrade(conn, ref, acc)
        end
    after
      10_000 -> {:error, :upgrade_timeout}
    end
  end

  @impl true
  def handle_call({:command, method, params, session_id}, from, state) do
    id = state.next_id

    payload =
      %{id: id, method: method, params: params}
      |> then(fn p -> if session_id, do: Map.put(p, :sessionId, session_id), else: p end)
      |> Jason.encode!()

    case send_frame(state, {:text, payload}) do
      {:ok, state} ->
        {:noreply, %{state | next_id: id + 1, pending: Map.put(state.pending, id, from)}}

      {:error, state, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:take_events, fun}, _from, state) do
    {taken, rest} = Enum.split_with(Enum.reverse(state.events), fun)
    {:reply, taken, %{state | events: Enum.reverse(rest)}}
  end

  def handle_call({:await_event, fun, timeout}, from, state) do
    events = Enum.reverse(state.events)

    case Enum.find_index(events, fun) do
      nil ->
        ref = make_ref()
        timer = Process.send_after(self(), {:await_timeout, ref}, timeout)
        {:noreply, %{state | waiters: [{ref, fun, from, timer} | state.waiters]}}

      index ->
        {event, rest} = List.pop_at(events, index)
        {:reply, {:ok, event}, %{state | events: Enum.reverse(rest)}}
    end
  end

  def handle_call({:wait_for_load, session_id, timeout}, from, state) do
    if loading_frames?(state, session_id) do
      ref = make_ref()
      timer = Process.send_after(self(), {:load_timeout, ref}, timeout)
      {:noreply, %{state | load_waiters: [{ref, session_id, from, timer} | state.load_waiters]}}
    else
      {:reply, :ok, state}
    end
  end

  def handle_call(:get_meta, _from, state), do: {:reply, state.meta, state}

  def handle_call({:update_meta, fun}, _from, state) do
    meta = fun.(state.meta)
    {:reply, meta, %{state | meta: meta}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:stop, :normal, state}
  end

  def handle_info({:load_timeout, ref}, state) do
    case Enum.split_with(state.load_waiters, fn {r, _, _, _} -> r == ref end) do
      {[{_, session_id, from, _}], rest} ->
        GenServer.reply(from, :timeout)
        # Forget whatever we believed was loading; it never finished.
        {:noreply, %{state | load_waiters: rest, loading: Map.delete(state.loading, session_id)}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:await_timeout, ref}, state) do
    case Enum.split_with(state.waiters, fn {r, _, _, _} -> r == ref end) do
      {[{_, _, from, _}], rest} ->
        GenServer.reply(from, :timeout)
        {:noreply, %{state | waiters: rest}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(message, state) do
    case Mint.WebSocket.stream(state.conn, message) do
      {:ok, conn, responses} ->
        state = %{state | conn: conn}
        handle_responses(responses, state)

      {:error, conn, reason, _responses} ->
        stop_closed(%{state | conn: conn}, reason)

      :unknown ->
        {:noreply, state}
    end
  end

  defp handle_responses(responses, state) do
    Enum.reduce_while(responses, {:noreply, state}, fn
      {:data, ref, data}, {:noreply, %{ref: ref} = state} ->
        case Mint.WebSocket.decode(state.websocket, data) do
          {:ok, websocket, frames} ->
            case handle_frames(frames, %{state | websocket: websocket}) do
              {:ok, state} -> {:cont, {:noreply, state}}
              {:closed, state} -> {:halt, stop_closed(state, :closed)}
            end

          {:error, websocket, reason} ->
            {:halt, stop_closed(%{state | websocket: websocket}, reason)}
        end

      {:done, _ref}, {:noreply, state} ->
        {:halt, stop_closed(state, :closed)}

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp handle_frames(frames, state) do
    Enum.reduce_while(frames, {:ok, state}, fn
      {:text, text}, {:ok, state} ->
        {:cont, {:ok, handle_message(Jason.decode!(text), state)}}

      {:ping, data}, {:ok, state} ->
        case send_frame(state, {:pong, data}) do
          {:ok, state} -> {:cont, {:ok, state}}
          {:error, state, _} -> {:halt, {:closed, state}}
        end

      {:close, _code, _reason}, {:ok, state} ->
        {:halt, {:closed, state}}

      _, acc ->
        {:cont, acc}
    end)
  end

  defp handle_message(%{"id" => id} = message, state) do
    case Map.pop(state.pending, id) do
      {nil, _} ->
        state

      {from, pending} ->
        reply =
          case message do
            %{"error" => %{"code" => code, "message" => msg}} ->
              {:error, %{code: code, message: msg}}

            %{"error" => error} ->
              {:error, %{code: -1, message: inspect(error)}}

            _ ->
              {:ok, Map.get(message, "result", %{})}
          end

        GenServer.reply(from, reply)
        %{state | pending: pending}
    end
  end

  defp handle_message(%{"method" => method} = event, state) do
    state = track_loading(method, event, state)

    if method in @buffered_events do
      buffer_event(event, state)
    else
      state
    end
  end

  defp handle_message(_other, state), do: state

  defp track_loading(method, event, state)
       when method in ["Page.frameStartedLoading", "Page.frameScheduledNavigation"] do
    session_id = event["sessionId"]
    frame_id = get_in(event, ["params", "frameId"])
    frames = Map.get(state.loading, session_id, MapSet.new()) |> MapSet.put(frame_id)
    %{state | loading: Map.put(state.loading, session_id, frames)}
  end

  defp track_loading(method, event, state)
       when method in ["Page.frameStoppedLoading", "Page.frameDetached"] do
    session_id = event["sessionId"]
    frame_id = get_in(event, ["params", "frameId"])
    frames = Map.get(state.loading, session_id, MapSet.new()) |> MapSet.delete(frame_id)
    state = %{state | loading: Map.put(state.loading, session_id, frames)}

    if MapSet.size(frames) == 0 do
      {ready, waiting} =
        Enum.split_with(state.load_waiters, fn {_, sid, _, _} -> sid == session_id end)

      for {_, _, from, timer} <- ready do
        Process.cancel_timer(timer)
        GenServer.reply(from, :ok)
      end

      %{state | load_waiters: waiting}
    else
      state
    end
  end

  defp track_loading("Target.detachedFromTarget", event, state) do
    session_id = get_in(event, ["params", "sessionId"])
    %{state | loading: Map.delete(state.loading, session_id)}
  end

  defp track_loading(_method, _event, state), do: state

  defp loading_frames?(state, session_id) do
    case Map.get(state.loading, session_id) do
      nil -> false
      frames -> MapSet.size(frames) > 0
    end
  end

  defp buffer_event(event, state) do
    {matched, waiters} =
      Enum.split_with(state.waiters, fn {_, fun, _, _} -> safe_match?(fun, event) end)

    case matched do
      [] ->
        %{state | events: Enum.take([event | state.events], 5_000)}

      [{_ref, _fun, from, timer} | others] ->
        Process.cancel_timer(timer)
        GenServer.reply(from, {:ok, event})
        %{state | waiters: others ++ waiters}
    end
  end

  defp safe_match?(fun, event) do
    fun.(event)
  rescue
    _ -> false
  end

  defp send_frame(state, frame) do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(state.websocket, frame),
         state = %{state | websocket: websocket},
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:ok, %{state | conn: conn}}
    else
      {:error, %Mint.WebSocket{} = websocket, reason} ->
        {:error, %{state | websocket: websocket}, reason}

      {:error, conn, reason} ->
        {:error, %{state | conn: conn}, reason}
    end
  end

  defp stop_closed(state, reason) do
    for {_id, from} <- state.pending, do: GenServer.reply(from, {:error, :closed})

    for {_, _, from, timer} <- state.waiters ++ state.load_waiters do
      Process.cancel_timer(timer)
      GenServer.reply(from, :timeout)
    end

    {:stop, :normal,
     %{state | pending: %{}, waiters: [], load_waiters: [], status: {:closed, reason}}}
  end

  @impl true
  def terminate(_reason, %{conn: conn, status: :open} = state) do
    _ = send_frame(state, :close)
    Mint.HTTP.close(conn)
    :ok
  end

  def terminate(_reason, _state), do: :ok
end
