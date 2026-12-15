defmodule WallabyLightpanda do
  @moduledoc """
  A [Wallaby](https://github.com/elixir-wallaby/wallaby) driver for the
  [Lightpanda](https://lightpanda.io) headless browser.

  The driver starts `lightpanda serve` and talks to it over the Chrome
  DevTools Protocol. Each Wallaby session gets its own CDP connection, and
  Lightpanda gives every connection its own browser, so sessions never share
  cookies or storage.

  ## Usage

      # config/test.exs
      config :wallaby, driver: WallabyLightpanda

  Install the browser with:

      mix lightpanda.install

  ## Configuration

      config :wallaby, :lightpanda,
        # Path to the lightpanda binary. Defaults to the binary installed by
        # `mix lightpanda.install`, then `lightpanda` in PATH.
        path: "/usr/local/bin/lightpanda",
        # Version installed by `mix lightpanda.install`.
        version: "1.0.9",
        # Extra arguments passed to `lightpanda serve`.
        args: [],
        # Sub-resources Lightpanda loads (see `lightpanda help serve`).
        load_resources: ["stylesheet", "iframe"],
        # Lightpanda's own log level. Page errors are already reported by
        # Wallaby, so only Lightpanda errors are logged by default.
        log_level: "error",
        # Viewport of new sessions (Wallaby's Chrome driver uses 1280x800).
        window_size: [width: 1280, height: 800],
        # Milliseconds to wait for a page load triggered by an action.
        page_load_timeout: 10_000

  ## Session options

  `Wallaby.start_session/1` accepts:

    * `:window_size` - `[width: 1280, height: 800]`
    * `:metadata` - Ecto sandbox metadata. It is appended to the user agent,
      as the Chrome driver does, so `Phoenix.Ecto.SQL.Sandbox` can read it.
    * `:user_agent` - overrides the user agent. Lightpanda refuses user agents
      containing `Mozilla`.

  ## Limitations

  Lightpanda does not render pages: screenshots are approximations and there
  is no real layout engine behind element sizes and positions.
  """

  use Supervisor

  @behaviour Wallaby.Driver

  alias Wallaby.{Element, Session}
  alias WallabyLightpanda.CDP.Connection
  alias WallabyLightpanda.{Installer, JS, Keys, Server}

  @registry WallabyLightpanda.Registry
  @connections WallabyLightpanda.ConnectionSupervisor
  @server WallabyLightpanda.Server

  @default_window_size %{"width" => 1920, "height" => 1080}

  ## Supervision

  @doc false
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, :ok, opts)
  end

  @impl Supervisor
  def init(:ok) do
    {:ok, binary} = Installer.find_binary()

    children = [
      {Registry, keys: :unique, name: @registry},
      {DynamicSupervisor, strategy: :one_for_one, name: @connections},
      {Server, name: @server, binary: binary, args: server_args()}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  defp server_args do
    config = Application.get_env(:wallaby, :lightpanda, [])
    resources = Keyword.get(config, :load_resources, ["stylesheet", "iframe"])
    log_level = Keyword.get(config, :log_level, "error")

    ["--log-level", log_level] ++
      Enum.flat_map(resources, &["--load-resources", &1]) ++ Keyword.get(config, :args, [])
  end

  @doc false
  def default_capabilities, do: %{}

  @doc false
  def validate do
    case Installer.find_binary() do
      {:ok, _path} ->
        :ok

      :error ->
        {:error,
         Wallaby.DependencyError.exception("""
         Wallaby can't find the Lightpanda browser.

         Install it with:

             mix lightpanda.install

         or point Wallaby at an existing binary:

             config :wallaby, :lightpanda, path: "/path/to/lightpanda"
         """)}
    end
  end

  ## Sessions

  @impl Wallaby.Driver
  def start_session(opts \\ []) do
    id = random_id()
    # Wallaby's SessionStore sends an HTTP DELETE to `session_url` when the
    # owning process exits, so it must be a real (and fast) HTTP url. The
    # Lightpanda server answers it with a 404.
    session_url = Server.base_url(@server) <> "session/#{id}"

    with {:ok, conn} <- start_connection(session_url, self()),
         {:ok, meta} <- open_page(conn, opts) do
      Connection.update_meta(conn, fn _ -> meta end)

      session = %Session{
        id: id,
        session_url: session_url,
        url: session_url,
        driver: __MODULE__,
        server: @server,
        capabilities: Keyword.get(opts, :capabilities, %{})
      }

      window_size = Keyword.get_lazy(opts, :window_size, &default_session_window_size/0)
      {:ok, _} = set_window_size(session, window_size[:width], window_size[:height])

      {:ok, session}
    end
  end

  defp start_connection(session_url, owner) do
    ws_url = Server.ws_url(@server)
    name = {:via, Registry, {@registry, session_url}}
    spec = {Connection, url: ws_url, name: name, owner: owner}

    case DynamicSupervisor.start_child(@connections, spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_page(conn, opts) do
    with {:ok, %{"browserContextId" => context_id}} <-
           Connection.command(conn, "Target.createBrowserContext", %{}),
         {:ok, %{"targetId" => target_id}} <-
           Connection.command(conn, "Target.createTarget", %{
             url: "about:blank",
             browserContextId: context_id
           }),
         {:ok, session_id} <- attach(conn, target_id, user_agent(opts)) do
      {:ok,
       %{
         context_id: context_id,
         target_id: target_id,
         session_id: session_id,
         handles: [target_id],
         names: %{},
         targets: %{target_id => session_id},
         frames: [],
         mouse: {0, 0},
         touch: nil,
         window_size: nil,
         window_position: %{"x" => 0, "y" => 0},
         user_agent: user_agent(opts)
       }}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp attach(conn, target_id, user_agent) do
    with {:ok, %{"sessionId" => session_id}} <-
           Connection.command(conn, "Target.attachToTarget", %{targetId: target_id, flatten: true}),
         :ok <- prepare_page(conn, session_id, user_agent) do
      {:ok, session_id}
    end
  end

  defp prepare_page(conn, session_id, user_agent) do
    commands = [
      {"Page.enable", %{}},
      {"Runtime.enable", %{}},
      {"Runtime.addBinding", %{name: JS.popup_binding()}},
      {"Page.addScriptToEvaluateOnNewDocument", %{source: JS.popup_shim()}}
    ]

    result =
      Enum.reduce_while(commands, :ok, fn {method, params}, :ok ->
        case Connection.command(conn, method, params, session_id: session_id) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with :ok <- result do
      set_user_agent(conn, session_id, user_agent)
    end
  end

  defp user_agent(opts) do
    base = Keyword.get(opts, :user_agent)

    case {base, opts[:metadata]} do
      {nil, nil} -> nil
      {nil, metadata} -> Wallaby.Metadata.append("Lightpanda/1.0", metadata)
      {ua, metadata} -> Wallaby.Metadata.append(ua, metadata)
    end
  end

  defp set_user_agent(conn, session_id, user_agent) do
    case user_agent do
      nil ->
        :ok

      ua ->
        with {:ok, _} <-
               Connection.command(conn, "Emulation.setUserAgentOverride", %{userAgent: ua},
                 session_id: session_id
               ) do
          :ok
        end
    end
  end

  @impl Wallaby.Driver
  def end_session(%Session{} = session) do
    case lookup(session) do
      {:ok, conn} -> Connection.close(conn)
      :error -> :ok
    end

    :ok
  end

  @doc false
  def blank_page?(session) do
    case current_url(session) do
      {:ok, url} -> url in ["about:blank", ""]
      _ -> false
    end
  end

  ## Navigation and page

  @impl Wallaby.Driver
  def visit(%Session{} = session, url) do
    with_page(session, fn ctx ->
      Connection.take_events(ctx.conn, &(&1["method"] == "Page.loadEventFired"))

      with {:ok, result} <- page_command(ctx, "Page.navigate", %{url: url}) do
        case result do
          %{"errorText" => error} when is_binary(error) and error != "" ->
            {:error, error}

          _ ->
            Connection.update_meta(ctx.conn, &Map.put(&1, :frames, []))
            Connection.wait_for_load(ctx.conn, ctx.session_id, page_load_timeout())
            :ok
        end
      end
    end)
  end

  @impl Wallaby.Driver
  def current_url(%Session{} = session) do
    with_page(session, fn ctx -> evaluate_top(ctx, "window.location.href") end)
  end

  @impl Wallaby.Driver
  def current_path(%Session{} = session) do
    with {:ok, url} <- current_url(session) do
      {:ok, URI.parse(url).path}
    end
  end

  @impl Wallaby.Driver
  def page_title(%Session{} = session) do
    with_page(session, fn ctx -> evaluate_top(ctx, "document.title") end)
  end

  @impl Wallaby.Driver
  def page_source(%Session{} = session) do
    with_page(session, fn ctx ->
      call_on_root(ctx, """
      function() {
        var doc = this;
        var doctype = "";
        if (doc.doctype) {
          var dt = doc.doctype;
          doctype = "<!DOCTYPE " + dt.name +
            (dt.publicId ? ' PUBLIC "' + dt.publicId + '"' : "") +
            (!dt.publicId && dt.systemId ? " SYSTEM" : "") +
            (dt.systemId ? ' "' + dt.systemId + '"' : "") + ">";
        }
        return doctype + (doc.documentElement ? doc.documentElement.outerHTML : "");
      }
      """)
    end)
  end

  ## Cookies

  @impl Wallaby.Driver
  def cookies(%Session{} = session) do
    with_page(session, fn ctx ->
      with {:ok, url} <- evaluate_top(ctx, "window.location.href"),
           {:ok, %{"cookies" => cookies}} <-
             page_command(ctx, "Network.getCookies", %{urls: [url]}) do
        {:ok, Enum.map(cookies, &to_webdriver_cookie/1)}
      end
    end)
  end

  defp to_webdriver_cookie(cookie) do
    base = %{
      "name" => cookie["name"],
      "value" => cookie["value"],
      "path" => cookie["path"],
      "domain" => cookie["domain"],
      "secure" => cookie["secure"],
      "httpOnly" => cookie["httpOnly"]
    }

    base =
      case cookie["sameSite"] do
        nil -> base
        same_site -> Map.put(base, "sameSite", same_site)
      end

    case cookie["expires"] do
      expires when is_number(expires) and expires > 0 ->
        Map.put(base, "expiry", trunc(expires))

      _ ->
        base
    end
  end

  @impl Wallaby.Driver
  def set_cookie(%Session{} = session, key, value, attributes \\ []) do
    with_page(session, fn ctx ->
      with {:ok, url} <- evaluate_top(ctx, "window.location.href") do
        attributes = Map.new(attributes)

        params =
          %{name: key, value: value, url: url}
          |> put_present(:path, attributes[:path])
          |> put_present(:domain, attributes[:domain])
          |> put_present(:secure, attributes[:secure])
          |> put_present(:httpOnly, attributes[:httpOnly])
          |> put_present(:expires, attributes[:expiry])

        case page_command(ctx, "Network.setCookie", params) do
          {:ok, %{"success" => false}} -> {:error, :invalid_cookie_domain}
          {:ok, _} -> verify_cookie_set(ctx, url, key, params)
          {:error, _} -> {:error, :invalid_cookie_domain}
        end
      end
    end)
  end

  defp verify_cookie_set(ctx, url, key, params) do
    # Lightpanda accepts cookies for foreign domains without storing them.
    if Map.has_key?(params, :domain) do
      case page_command(ctx, "Network.getCookies", %{urls: [url]}) do
        {:ok, %{"cookies" => cookies}} ->
          if Enum.any?(cookies, &(&1["name"] == key)),
            do: {:ok, []},
            else: {:error, :invalid_cookie_domain}

        _ ->
          {:ok, []}
      end
    else
      {:ok, []}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  ## Windows

  @impl Wallaby.Driver
  def window_handle(parent) do
    with_page(parent, fn ctx -> {:ok, ctx.meta.target_id} end)
  end

  @impl Wallaby.Driver
  def window_handles(parent) do
    with_page(parent, fn ctx -> {:ok, sync_targets(ctx).handles} end)
  end

  # Opens the popups pages asked for (see `JS.popup_shim/0`) and forgets
  # destroyed targets.
  defp sync_targets(ctx) do
    binding = JS.popup_binding()

    events =
      Connection.take_events(ctx.conn, fn event ->
        (event["method"] == "Runtime.bindingCalled" and
           get_in(event, ["params", "name"]) == binding) or
          event["method"] in ["Target.targetDestroyed", "Target.detachedFromTarget"]
      end)

    Enum.each(events, &apply_target_event(ctx, &1))
    Connection.get_meta(ctx.conn)
  end

  defp apply_target_event(ctx, %{"method" => "Runtime.bindingCalled", "params" => params}) do
    with {:ok, %{"url" => url} = request} <- Jason.decode(params["payload"] || ""),
         {:ok, target_id, session_id} <- open_window(ctx, url) do
      Connection.update_meta(ctx.conn, fn meta ->
        %{
          meta
          | handles: meta.handles ++ [target_id],
            targets: Map.put(meta.targets, target_id, session_id),
            names: Map.put(meta.names, request["name"] || "", target_id)
        }
      end)
    end
  end

  defp apply_target_event(ctx, %{"method" => "Target.targetDestroyed", "params" => params}) do
    Connection.update_meta(ctx.conn, &forget_target(&1, params["targetId"]))
  end

  defp apply_target_event(ctx, %{"method" => "Target.detachedFromTarget", "params" => params}) do
    Connection.update_meta(ctx.conn, fn meta ->
      case params["targetId"] ||
             Enum.find_value(meta.targets, fn {t, s} -> s == params["sessionId"] && t end) do
        nil -> meta
        target_id -> forget_target(meta, target_id)
      end
    end)
  end

  defp open_window(ctx, url) do
    meta = ctx.meta

    with {:ok, %{"targetId" => target_id}} <-
           Connection.command(ctx.conn, "Target.createTarget", %{
             url: "about:blank",
             browserContextId: meta.context_id
           }),
         {:ok, session_id} <- attach(ctx.conn, target_id, meta.user_agent),
         {:ok, _} <-
           Connection.command(ctx.conn, "Page.navigate", %{url: url}, session_id: session_id) do
      Connection.wait_for_load(ctx.conn, session_id, page_load_timeout())
      {:ok, target_id, session_id}
    end
  end

  defp forget_target(meta, nil), do: meta

  defp forget_target(meta, target_id) do
    %{
      meta
      | handles: List.delete(meta.handles, target_id),
        targets: Map.delete(meta.targets, target_id),
        names: Map.reject(meta.names, fn {_name, id} -> id == target_id end)
    }
  end

  @impl Wallaby.Driver
  def focus_window(parent, handle) do
    with_page(parent, fn ctx ->
      meta = sync_targets(ctx)
      handle = Map.get(meta.names, handle, handle)

      case Map.fetch(meta.targets, handle) do
        {:ok, session_id} ->
          Connection.update_meta(ctx.conn, fn meta ->
            %{meta | target_id: handle, session_id: session_id, frames: []}
          end)

          {:ok, nil}

        :error ->
          {:error, :no_such_window}
      end
    end)
  end

  @impl Wallaby.Driver
  def close_window(parent) do
    with_page(parent, fn ctx ->
      target_id = ctx.meta.target_id

      Connection.command(ctx.conn, "Target.closeTarget", %{targetId: target_id})
      Connection.update_meta(ctx.conn, &forget_target(&1, target_id))
      {:ok, nil}
    end)
  end

  @impl Wallaby.Driver
  def get_window_size(parent) do
    with_page(parent, fn ctx ->
      case ctx.meta.window_size do
        nil ->
          case evaluate_top(
                 ctx,
                 "[window.outerWidth || window.innerWidth, window.outerHeight || window.innerHeight]"
               ) do
            {:ok, [w, h]} when is_number(w) and is_number(h) and w > 0 ->
              {:ok, %{"width" => w, "height" => h}}

            _ ->
              {:ok, @default_window_size}
          end

        size ->
          {:ok, size}
      end
    end)
  end

  @impl Wallaby.Driver
  def set_window_size(parent, width, height) do
    with_page(parent, fn ctx ->
      page_command(ctx, "Emulation.setDeviceMetricsOverride", %{
        width: width,
        height: height,
        deviceScaleFactor: 1,
        mobile: false
      })

      Connection.update_meta(ctx.conn, fn meta ->
        %{meta | window_size: %{"width" => width, "height" => height}}
      end)

      {:ok, %{}}
    end)
  end

  @impl Wallaby.Driver
  def get_window_position(parent) do
    with_page(parent, fn ctx -> {:ok, ctx.meta.window_position} end)
  end

  @impl Wallaby.Driver
  def set_window_position(parent, x, y) do
    with_page(parent, fn ctx ->
      Connection.update_meta(ctx.conn, fn meta ->
        %{meta | window_position: %{"x" => x, "y" => y}}
      end)

      {:ok, %{}}
    end)
  end

  @impl Wallaby.Driver
  def maximize_window(parent) do
    with {:ok, _} <-
           set_window_size(parent, @default_window_size["width"], @default_window_size["height"]),
         {:ok, _} <- set_window_position(parent, 0, 0) do
      {:ok, %{}}
    end
  end

  ## Frames

  @impl Wallaby.Driver
  def focus_frame(parent, nil) do
    with_page(parent, fn ctx ->
      Connection.update_meta(ctx.conn, &Map.put(&1, :frames, []))
      {:ok, nil}
    end)
  end

  def focus_frame(parent, %Element{id: frame_id}) do
    with_page(parent, fn ctx ->
      with {:ok, %{"objectId" => doc_id}} <- call_raw(ctx, frame_id, JS.content_document(), []) do
        Connection.update_meta(ctx.conn, fn meta -> %{meta | frames: meta.frames ++ [doc_id]} end)
        {:ok, nil}
      end
    end)
  end

  @impl Wallaby.Driver
  def focus_parent_frame(parent) do
    with_page(parent, fn ctx ->
      Connection.update_meta(ctx.conn, fn meta ->
        %{meta | frames: Enum.drop(meta.frames, -1)}
      end)

      {:ok, nil}
    end)
  end

  ## Dialogs

  @impl Wallaby.Driver
  def accept_alert(session, fun), do: handle_dialog(session, true, nil, fun)

  @doc false
  def dismiss_alert(session, fun), do: handle_dialog(session, false, nil, fun)

  @impl Wallaby.Driver
  def accept_confirm(session, fun), do: handle_dialog(session, true, nil, fun)

  @impl Wallaby.Driver
  def dismiss_confirm(session, fun), do: handle_dialog(session, false, nil, fun)

  @impl Wallaby.Driver
  def accept_prompt(session, input, fun), do: handle_dialog(session, true, input, fun)

  @impl Wallaby.Driver
  def dismiss_prompt(session, fun), do: handle_dialog(session, false, nil, fun)

  defp handle_dialog(session, accept?, prompt_text, fun) do
    {conn, meta} = context!(session)
    dialog? = &(&1["method"] == "Page.javascriptDialogOpening")
    Connection.take_events(conn, dialog?)

    params =
      if is_nil(prompt_text),
        do: %{accept: accept?},
        else: %{accept: accept?, promptText: prompt_text}

    {:ok, _} =
      Connection.command(conn, "LP.handleJavaScriptDialog", params, session_id: meta.session_id)

    fun.(session)

    case Connection.await_event(conn, dialog?, 1_000) do
      {:ok, %{"params" => %{"message" => message}}} -> message
      :timeout -> nil
    end
  end

  ## Elements

  @impl Wallaby.Driver
  def find_elements(parent, {using, selector}) when using in [:css, :xpath] do
    with_page(parent, fn ctx ->
      root_result =
        case parent do
          %Element{id: object_id} -> {:ok, object_id}
          %Session{} -> root_object(ctx)
        end

      with {:ok, root} <- root_result,
           {:ok, %{"objectId" => array_id}} <-
             call_raw(ctx, root, JS.find_elements(), [Atom.to_string(using), selector]),
           {:ok, ids} <- array_object_ids(ctx, array_id) do
        {:ok, Enum.map(ids, &cast_element(parent, &1))}
      else
        {:ok, %{"type" => "object"}} -> {:ok, []}
        other -> other
      end
    end)
  end

  defp array_object_ids(ctx, array_id) do
    with {:ok, %{"result" => props}} <-
           page_command(ctx, "Runtime.getProperties", %{objectId: array_id, ownProperties: true}) do
      ids =
        props
        |> Enum.filter(fn prop -> match?({_, ""}, Integer.parse(prop["name"] || "")) end)
        |> Enum.sort_by(fn prop -> String.to_integer(prop["name"]) end)
        |> Enum.map(fn prop -> get_in(prop, ["value", "objectId"]) end)
        |> Enum.reject(&is_nil/1)

      {:ok, ids}
    end
  end

  defp cast_element(parent, object_id) do
    %Element{
      id: object_id,
      session_url: parent.session_url,
      url: parent.session_url <> "/element/" <> object_id,
      parent: parent,
      driver: __MODULE__
    }
  end

  @impl Wallaby.Driver
  def attribute(%Element{} = element, name) do
    element_call(element, JS.attribute(), [name])
  end

  @impl Wallaby.Driver
  def text(%Element{} = element) do
    element_call(element, JS.text(), [])
  end

  @impl Wallaby.Driver
  def displayed(%Element{} = element) do
    element_call(element, JS.displayed(), [])
  end

  @impl Wallaby.Driver
  def selected(%Element{} = element) do
    element_call(element, JS.selected(), [])
  end

  @impl Wallaby.Driver
  def clear(%Element{} = element) do
    with_page(element, fn ctx ->
      case call_value(ctx, element.id, JS.clear(), []) do
        {:ok, "ok"} -> {:ok, nil}
        {:ok, "not_interactable"} -> {:error, :invalid_element_state}
        other -> other
      end
    end)
  end

  @impl Wallaby.Driver
  def click(%Element{} = element) do
    with_page(element, fn ctx ->
      case call_value(ctx, element.id, JS.input_type(), []) do
        {:ok, "option"} -> click_option(ctx, element)
        {:ok, _} -> click_node(ctx, element)
        error -> error
      end
    end)
  end

  # Lightpanda's click does not change a <select>'s selection, so options
  # are selected the way a user picking them from the list would.
  defp click_option(ctx, element) do
    with {:ok, _} <- call_value(ctx, element.id, JS.select_option(), []) do
      settle(ctx)
      {:ok, nil}
    end
  end

  defp click_node(ctx, element) do
    with {:ok, node} <- describe(ctx, element.id),
         _ <- call_value(ctx, element.id, JS.rect(), []),
         {:ok, _} <- page_command(ctx, "LP.clickNode", %{backendNodeId: node["backendNodeId"]}) do
      settle(ctx)
      {:ok, nil}
    else
      {:error, %{message: message}} -> {:error, message}
      other -> other
    end
  end

  defp describe(ctx, object_id) do
    case page_command(ctx, "DOM.describeNode", %{objectId: object_id}) do
      {:ok, %{"node" => node}} -> {:ok, node}
      {:error, error} -> {:error, map_cdp_error(error)}
    end
  end

  @impl Wallaby.Driver
  def set_value(%Element{} = element, value) do
    send_keys(element, [to_string(value)])
  end

  @impl Wallaby.Driver
  def send_keys(%Element{} = element, keys) when is_list(keys) do
    with_page(element, fn ctx ->
      with {:ok, type} <- call_value(ctx, element.id, JS.input_type(), []) do
        cond do
          type == "file" ->
            upload_files(ctx, element, keys)

          true ->
            with {:ok, _} <- call_value(ctx, element.id, JS.focus(), []) do
              # Lightpanda sanitizes email and url inputs on every keystroke,
              # dropping a space before the next character arrives, so plain
              # text is inserted in one go there.
              type_keys(ctx, keys, type in ["email", "url"])
            end
        end
      end
    end)
  end

  def send_keys(%Session{} = session, keys) when is_list(keys) do
    with_page(session, fn ctx -> type_keys(ctx, keys) end)
  end

  defp upload_files(ctx, element, keys) do
    files =
      keys
      |> Enum.map(&to_string/1)
      |> Enum.join()
      |> String.split("\n", trim: true)
      |> Enum.map(&Path.expand/1)
      # Like Chrome, attaching a file that does not exist does nothing.
      |> Enum.filter(&File.regular?/1)

    if files == [] do
      {:ok, nil}
    else
      case page_command(ctx, "DOM.setFileInputFiles", %{files: files, objectId: element.id}) do
        {:ok, _} -> {:ok, nil}
        {:error, error} -> {:error, map_cdp_error(error)}
      end
    end
  end

  defp type_keys(ctx, keys, insert_text? \\ false) do
    events = Keys.events(keys)
    events = if insert_text?, do: Keys.coalesce_text(events), else: events

    Enum.each(events, fn
      {:insert_text, text} -> page_command(ctx, "Input.insertText", %{text: text})
      params -> page_command(ctx, "Input.dispatchKeyEvent", params)
    end)

    settle(ctx)
    {:ok, nil}
  end

  @doc false
  def element_size(%Element{} = element) do
    with {:ok, rect} <- element_call(element, JS.rect(), []) do
      {:ok, {rect["width"], rect["height"]}}
    end
  end

  @doc false
  def element_location(%Element{} = element) do
    with {:ok, rect} <- element_call(element, JS.rect(), []) do
      {:ok, {rect["x"], rect["y"]}}
    end
  end

  ## Scripts

  @impl Wallaby.Driver
  def execute_script(parent, script, arguments \\ []) do
    with_page(parent, fn ctx ->
      with {:ok, root} <- root_object(ctx) do
        result = call_value(ctx, root, JS.execute(), [script | arguments])
        settle(ctx)
        script_result(result)
      end
    end)
  end

  @impl Wallaby.Driver
  def execute_script_async(parent, script, arguments \\ []) do
    with_page(parent, fn ctx ->
      with {:ok, root} <- root_object(ctx) do
        result = call_value(ctx, root, JS.execute_async(), [script | arguments], await: true)
        settle(ctx)
        script_result(result)
      end
    end)
  end

  defp script_result({:error, {:js_error, message}}), do: raise(Wallaby.JSError, message)
  defp script_result(other), do: other

  ## Screenshots

  @impl Wallaby.Driver
  def take_screenshot(%Element{} = element) do
    with_page(element, fn ctx ->
      clip =
        case call_value(ctx, element.id, JS.rect(), []) do
          {:ok, %{"x" => x, "y" => y, "width" => w, "height" => h}} when w > 0 and h > 0 ->
            %{clip: %{x: x, y: y, width: w, height: h, scale: 1}}

          _ ->
            %{}
        end

      capture(ctx, Map.put(clip, :format, "png"))
    end)
  end

  def take_screenshot(%Session{} = session) do
    with_page(session, fn ctx -> capture(ctx, %{format: "png"}) end)
  end

  defp capture(ctx, params) do
    case page_command(ctx, "Page.captureScreenshot", params) do
      {:ok, %{"data" => data}} -> Base.decode64!(data)
      {:error, _} when is_map_key(params, :clip) -> capture(ctx, Map.delete(params, :clip))
      {:error, reason} -> {:error, reason}
    end
  end

  ## Mouse and touch

  @button_names %{left: "left", middle: "middle", right: "right"}
  @button_masks %{left: 1, middle: 4, right: 2}

  @doc false
  def hover(%Element{} = element) do
    with_page(element, fn ctx ->
      with {:ok, {x, y}} <- center(ctx, element) do
        mouse_event(ctx, "mouseMoved", x, y, %{})
        Connection.update_meta(ctx.conn, &Map.put(&1, :mouse, {x, y}))
        {:ok, nil}
      end
    end)
  end

  @doc false
  def move_mouse_by(parent, x_offset, y_offset) do
    with_page(parent, fn ctx ->
      {x, y} = ctx.meta.mouse
      {x, y} = {x + x_offset, y + y_offset}
      mouse_event(ctx, "mouseMoved", x, y, %{})
      Connection.update_meta(ctx.conn, &Map.put(&1, :mouse, {x, y}))
      {:ok, nil}
    end)
  end

  @doc false
  def click(parent, button) when button in [:left, :middle, :right] do
    with_page(parent, fn ctx ->
      {x, y} = ctx.meta.mouse
      press(ctx, x, y, button, 1)
      settle(ctx)
      {:ok, nil}
    end)
  end

  @doc false
  def double_click(parent) do
    with_page(parent, fn ctx ->
      {x, y} = ctx.meta.mouse
      press(ctx, x, y, :left, 1)
      press(ctx, x, y, :left, 2)
      settle(ctx)
      {:ok, nil}
    end)
  end

  @doc false
  def button_down(parent, button) when button in [:left, :middle, :right] do
    with_page(parent, fn ctx ->
      {x, y} = ctx.meta.mouse

      mouse_event(ctx, "mousePressed", x, y, %{
        button: @button_names[button],
        buttons: @button_masks[button],
        clickCount: 1
      })

      {:ok, nil}
    end)
  end

  @doc false
  def button_up(parent, button) when button in [:left, :middle, :right] do
    with_page(parent, fn ctx ->
      {x, y} = ctx.meta.mouse

      mouse_event(ctx, "mouseReleased", x, y, %{
        button: @button_names[button],
        buttons: 0,
        clickCount: 1
      })

      settle(ctx)
      {:ok, nil}
    end)
  end

  defp press(ctx, x, y, button, count) do
    mouse_event(ctx, "mousePressed", x, y, %{
      button: @button_names[button],
      buttons: @button_masks[button],
      clickCount: count
    })

    mouse_event(ctx, "mouseReleased", x, y, %{
      button: @button_names[button],
      buttons: 0,
      clickCount: count
    })
  end

  defp mouse_event(ctx, type, x, y, extra) do
    page_command(ctx, "Input.dispatchMouseEvent", Map.merge(%{type: type, x: x, y: y}, extra))
  end

  @doc false
  def touch_down(session, element, x_or_offset \\ 0, y_or_offset \\ 0) do
    with_page(session, fn ctx ->
      point =
        case element do
          nil ->
            {:ok, {x_or_offset, y_or_offset}}

          %Element{} = element ->
            with {:ok, rect} <- call_value(ctx, element.id, JS.rect(), []) do
              {:ok, {rect["x"] + x_or_offset, rect["y"] + y_or_offset}}
            end
        end

      with {:ok, {x, y}} <- point do
        touch_event(ctx, "touchStart", [{x, y}])
        Connection.update_meta(ctx.conn, &Map.put(&1, :touch, {x, y}))
        {:ok, nil}
      end
    end)
  end

  @doc false
  def touch_up(session) do
    with_page(session, fn ctx ->
      touch_event(ctx, "touchEnd", [])
      Connection.update_meta(ctx.conn, &Map.put(&1, :touch, nil))
      settle(ctx)
      {:ok, nil}
    end)
  end

  @doc false
  def touch_move(session, x, y) do
    with_page(session, fn ctx ->
      touch_event(ctx, "touchMove", [{x, y}])
      Connection.update_meta(ctx.conn, &Map.put(&1, :touch, {x, y}))
      {:ok, nil}
    end)
  end

  @doc false
  def tap(%Element{} = element) do
    with_page(element, fn ctx ->
      with {:ok, {x, y}} <- center(ctx, element) do
        touch_event(ctx, "touchStart", [{x, y}])
        touch_event(ctx, "touchEnd", [])
        settle(ctx)
        {:ok, nil}
      end
    end)
  end

  @doc false
  def touch_scroll(%Element{} = element, x_offset, y_offset) do
    with_page(element, fn ctx ->
      with {:ok, {x, y}} <- center(ctx, element) do
        touch_event(ctx, "touchStart", [{x, y}])
        touch_event(ctx, "touchMove", [{x - x_offset, y - y_offset}])
        touch_event(ctx, "touchEnd", [])

        call_value(
          ctx,
          element.id,
          "function(dx, dy) { window.scrollBy(dx, dy); return true; }",
          [
            x_offset,
            y_offset
          ]
        )

        {:ok, nil}
      end
    end)
  end

  defp touch_event(ctx, type, points) do
    page_command(ctx, "Input.dispatchTouchEvent", %{
      type: type,
      touchPoints: Enum.map(points, fn {x, y} -> %{x: x, y: y} end)
    })
  end

  defp center(ctx, element) do
    with {:ok, rect} <- call_value(ctx, element.id, JS.rect(), []) do
      {:ok, {rect["x"] + rect["width"] / 2, rect["y"] + rect["height"] / 2}}
    end
  end

  ## Internals

  defp random_id do
    :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
  end

  # Matches the window size Wallaby's Chrome driver starts with.
  defp default_session_window_size do
    :wallaby
    |> Application.get_env(:lightpanda, [])
    |> Keyword.get(:window_size, width: 1280, height: 800)
  end

  defp page_load_timeout do
    :wallaby
    |> Application.get_env(:lightpanda, [])
    |> Keyword.get(:page_load_timeout, 10_000)
  end

  defp lookup(%{session_url: session_url}) do
    case Registry.lookup(@registry, session_url) do
      [{pid, _}] -> {:ok, pid}
      [] -> :error
    end
  end

  defp context!(parent) do
    case lookup(parent) do
      {:ok, conn} -> {conn, Connection.get_meta(conn)}
      :error -> raise "the Lightpanda session for #{parent.session_url} is closed"
    end
  end

  # Runs `fun` with the connection and current page state, waiting for
  # pending page loads first and reporting browser logs afterwards.
  defp with_page(parent, fun) do
    {conn, meta} = context!(parent)
    ctx = %{conn: conn, meta: meta, session_id: meta.session_id}
    Connection.wait_for_load(conn, meta.session_id, page_load_timeout())

    result = fun.(ctx)
    check_logs!(ctx)
    result
  end

  defp settle(ctx) do
    Connection.wait_for_load(ctx.conn, ctx.session_id, page_load_timeout())
  end

  defp page_command(ctx, method, params) do
    Connection.command(ctx.conn, method, params, session_id: ctx.session_id)
  end

  defp element_call(%Element{} = element, function, args) do
    with_page(element, fn ctx -> call_value(ctx, element.id, function, args) end)
  end

  defp evaluate_top(ctx, expression) do
    case page_command(ctx, "Runtime.evaluate", %{expression: expression, returnByValue: true}) do
      {:ok, %{"exceptionDetails" => details}} -> {:error, {:js_error, exception_message(details)}}
      {:ok, %{"result" => result}} -> {:ok, Map.get(result, "value")}
      {:error, error} -> {:error, map_cdp_error(error)}
    end
  end

  # The document queries run against: the focused frame's document, or the
  # page's document.
  defp root_object(ctx) do
    case List.last(ctx.meta.frames) do
      nil ->
        case page_command(ctx, "Runtime.evaluate", %{expression: "document"}) do
          {:ok, %{"result" => %{"objectId" => id}}} -> {:ok, id}
          {:ok, other} -> {:error, {:no_document, other}}
          {:error, error} -> {:error, map_cdp_error(error)}
        end

      frame_document ->
        {:ok, frame_document}
    end
  end

  defp call_on_root(ctx, function) do
    with {:ok, root} <- root_object(ctx) do
      call_value(ctx, root, function, [])
    end
  end

  defp call_value(ctx, object_id, function, args, opts \\ []) do
    case call(ctx, object_id, function, args, true, opts) do
      {:ok, result} -> {:ok, Map.get(result, "value")}
      error -> error
    end
  end

  defp call_raw(ctx, object_id, function, args) do
    call(ctx, object_id, function, args, false, [])
  end

  defp call(ctx, object_id, function, args, by_value?, opts) do
    params = %{
      objectId: object_id,
      functionDeclaration: function,
      arguments: Enum.map(args, &call_argument/1),
      returnByValue: by_value?,
      awaitPromise: Keyword.get(opts, :await, false)
    }

    case page_command(ctx, "Runtime.callFunctionOn", params) do
      {:ok, %{"exceptionDetails" => details}} ->
        message = exception_message(details)

        cond do
          String.contains?(message, JS.stale_marker()) -> {:error, :stale_reference}
          String.contains?(message, JS.invalid_selector_marker()) -> {:error, :invalid_selector}
          true -> {:error, {:js_error, message}}
        end

      {:ok, %{"result" => result}} ->
        {:ok, result}

      {:error, error} ->
        {:error, map_cdp_error(error)}
    end
  end

  defp call_argument(%Element{id: object_id}), do: %{objectId: object_id}

  # W3C (and legacy) web element references.
  defp call_argument(%{"element-6066-11e4-a52e-4f735466cecf" => object_id}),
    do: %{objectId: object_id}

  defp call_argument(%{"ELEMENT" => object_id}), do: %{objectId: object_id}
  defp call_argument(value), do: %{value: value}

  defp exception_message(details) do
    get_in(details, ["exception", "description"]) ||
      get_in(details, ["exception", "value"]) ||
      details["text"] || inspect(details)
  end

  @stale_messages [
    "Cannot find context",
    "Could not find object",
    "Invalid remote object",
    "No node with given id",
    "Could not find node",
    "InvalidNodeId",
    "Node is detached"
  ]

  defp map_cdp_error(%{message: message} = error) do
    if Enum.any?(@stale_messages, &String.contains?(message, &1)) do
      :stale_reference
    else
      error
    end
  end

  defp map_cdp_error(error), do: error

  ## Browser logs

  defp check_logs!(ctx) do
    events =
      Connection.take_events(ctx.conn, fn event ->
        event["method"] in ["Runtime.consoleAPICalled", "Runtime.exceptionThrown"]
      end)

    Enum.each(events, &handle_log/1)
  end

  defp handle_log(%{"method" => "Runtime.consoleAPICalled", "params" => params}) do
    if device = Wallaby.js_logger() do
      message =
        params
        |> Map.get("args", [])
        |> Enum.map_join(" ", &format_console_arg/1)

      IO.puts(device, message)
    end
  end

  defp handle_log(%{"method" => "Runtime.exceptionThrown", "params" => params}) do
    details = params["exceptionDetails"] || %{}
    message = exception_message(details)

    internal? =
      String.contains?(message, JS.stale_marker()) or
        String.contains?(message, JS.invalid_selector_marker())

    if Wallaby.js_errors?() and not internal? do
      raise Wallaby.JSError, message
    end
  end

  defp format_console_arg(%{"type" => "string", "value" => value}), do: value

  defp format_console_arg(%{"value" => value}) when is_map(value) or is_list(value) do
    "\n" <> Jason.encode!(value, pretty: true)
  end

  defp format_console_arg(%{"value" => value}), do: to_string(value)
  defp format_console_arg(%{"description" => description}), do: description
  defp format_console_arg(%{"type" => type}), do: type
end
