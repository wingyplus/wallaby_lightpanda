defmodule WallabyLightpanda.DriverTest do
  # Driver-specific cases on top of Wallaby's shared suite.
  use Wallaby.Integration.SessionCase, async: true

  describe "typing" do
    test "fills in quotes, backslashes and unicode", %{session: session} do
      for value <- [~s(say "hi"), "a\\b", "héllo wörld 👋"] do
        session
        |> visit("forms.html")
        |> fill_in(Query.text_field("name"), with: value)

        assert session |> find(Query.text_field("name")) |> Element.value() == value
      end
    end

    test "keeps spaces in email fields", %{session: session} do
      session
      |> visit("forms.html")
      |> fill_in(Query.text_field("email"), with: " a b ")

      assert session |> find(Query.text_field("email")) |> Element.value() =~ "a b"
    end

    test "newlines in a textarea", %{session: session} do
      session
      |> visit("forms.html")
      |> fill_in(Query.css("textarea[name=text]"), with: "line1\nline2")

      assert session |> find(Query.css("textarea[name=text]")) |> Element.value() ==
               "line1\nline2"
    end
  end

  describe "frames" do
    test "scripts run in the focused frame", %{session: session} do
      session
      |> visit("frames.html")
      |> focus_frame(Query.css("#frame1"))

      {:ok, title} = WallabyLightpanda.execute_script(session, "return document.title", [])
      assert title == "Page 1"

      focus_default_frame(session)

      {:ok, title} = WallabyLightpanda.execute_script(session, "return document.title", [])
      assert title == "Frames"
    end
  end

  describe "same-document navigation" do
    test "does not wait for a page load", %{session: session} do
      visit(session, "page_1.html")

      execute_script(session, """
      var a = document.createElement("a");
      a.href = "#section";
      a.id = "hash-link";
      a.textContent = "Hash link";
      document.body.appendChild(a);
      """)

      {elapsed, _} =
        :timer.tc(fn ->
          session
          |> click(Query.css("#hash-link"))
          |> execute_script("history.pushState({}, '', '#pushed')")
          |> execute_script("location.hash = '#assigned'")
          |> find(Query.css("h1"))
        end)

      assert elapsed < 2_000_000
      assert current_url(session) =~ "#assigned"
    end
  end
end

defmodule WallabyLightpanda.UserAgentTest do
  use ExUnit.Case, async: true

  # Records the User-Agent header of every request it receives.
  defp start_listener do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, packet: :raw])
    {:ok, port} = :inet.port(socket)
    test = self()

    spawn_link(fn -> accept_loop(socket, test) end)
    port
  end

  defp accept_loop(socket, test) do
    case :gen_tcp.accept(socket) do
      {:ok, client} ->
        spawn(fn -> serve(client, test) end)
        accept_loop(socket, test)

      _ ->
        :ok
    end
  end

  defp serve(client, test) do
    {:ok, request} = read_headers(client, "")
    [request_line | headers] = String.split(request, "\r\n")
    [_, path | _] = String.split(request_line, " ")

    ua =
      Enum.find_value(headers, fn line ->
        case String.split(line, ":", parts: 2) do
          [name, value] -> if String.downcase(name) == "user-agent", do: String.trim(value)
          _ -> nil
        end
      end)

    send(test, {:request, path, ua})
    body = "<html><head><title>ok</title></head><body>ok</body></html>"

    :gen_tcp.send(client, [
      "HTTP/1.1 200 OK\r\ncontent-type: text/html\r\nconnection: close\r\ncontent-length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ])

    :gen_tcp.close(client)
  end

  defp read_headers(client, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(client, 0, 5_000) do
        {:ok, data} -> read_headers(client, acc <> data)
        error -> error
      end
    end
  end

  test "each session sends its own Ecto sandbox metadata in the User-Agent header" do
    port = start_listener()

    results =
      [:one, :two]
      |> Enum.map(fn owner ->
        Task.async(fn ->
          {:ok, session} = Wallaby.start_session(metadata: %{owner: owner})
          Wallaby.Browser.visit(session, "http://127.0.0.1:#{port}/#{owner}")
          Wallaby.end_session(session)
          owner
        end)
      end)
      |> Enum.map(&Task.await(&1, 15_000))

    assert results == [:one, :two]

    for owner <- [:one, :two] do
      path = "/#{owner}"
      assert_receive {:request, ^path, ua}, 5_000
      assert ua =~ "BeamMetadata"
      assert Wallaby.Metadata.extract(ua) == %{owner: owner}
    end
  end
end

defmodule WallabyLightpanda.ValidateTest do
  use ExUnit.Case, async: false

  test "validate/0 names the install task when the browser is missing" do
    config = Application.get_env(:wallaby, :lightpanda, [])
    env_path = System.get_env("LIGHTPANDA_PATH")
    dir = Path.join(System.tmp_dir!(), "wallaby_lightpanda_empty_#{System.unique_integer()}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      Application.put_env(:wallaby, :lightpanda, config)
      if env_path, do: System.put_env("LIGHTPANDA_PATH", env_path)
      File.rm_rf!(dir)
    end)

    System.delete_env("LIGHTPANDA_PATH")
    Application.put_env(:wallaby, :lightpanda, install_dir: dir)

    if System.find_executable("lightpanda") do
      # A lightpanda in PATH would be found; nothing to check here.
      :ok
    else
      assert {:error, %Wallaby.DependencyError{message: message}} = WallabyLightpanda.validate()
      assert message =~ "mix lightpanda.install"
    end
  end
end
