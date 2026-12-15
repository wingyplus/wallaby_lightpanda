defmodule WallabyLightpanda.LiveViewTest do
  # Drives a real Phoenix LiveView application (see integration_test/live_app/live_app.ex).
  # The first render of a LiveView is static HTML, so every assertion here
  # checks something only the connected socket produces.
  use ExUnit.Case, async: true
  use Wallaby.DSL

  import Wallaby.Query, only: [css: 1, css: 2, button: 1, link: 1, text_field: 1]

  setup do
    {:ok, session} = Wallaby.start_session()
    {:ok, session: session, url: Application.fetch_env!(:wallaby_lightpanda, :live_url)}
  end

  defp connected(session, url, path) do
    session
    |> visit(url <> path)
    |> assert_has(css("[data-phx-main].phx-connected"))
  end

  defp timed(fun) do
    {micros, result} = :timer.tc(fun)
    {div(micros, 1000), result}
  end

  describe "connection" do
    test "the socket connects", %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> assert_has(css("#status", text: "Connected"))
    end

    test "each session's metadata reaches the socket's user agent", %{url: url} do
      {:ok, one} = Wallaby.start_session(metadata: %{session: :one})
      {:ok, two} = Wallaby.start_session(metadata: %{session: :two})

      for {session, expected} <- [{one, :one}, {two, :two}] do
        ua =
          session
          |> connected(url, "/")
          |> find(css("#user-agent"))
          |> Element.text()

        assert %{session: ^expected} = Wallaby.Metadata.extract(ua)
      end
    end

    test "the client connects when loaded with deferred scripts in <head>",
         %{session: session, url: url} do
      session
      |> connected(url, "/deferred")
      |> assert_has(css("#status", text: "Connected"))
      |> click(button("Increment"))
      |> assert_has(css("#count", text: "Count: 1"))
    end

    test "the page stays connected", %{session: session, url: url} do
      session = connected(session, url, "/")
      Process.sleep(1_000)

      session
      |> assert_has(css("[data-phx-main].phx-connected"))
      |> assert_has(css("#status", text: "Connected"))
    end

    test "server pushes reach the page without a browser action",
         %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> assert_has(css("#tick", text: "Server pushed"))
    end
  end

  describe "events" do
    test "phx-click", %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> click(button("Increment"))
      |> assert_has(css("#count", text: "Count: 1"))
      |> click(button("Increment"))
      |> assert_has(css("#count", text: "Count: 2"))
    end

    test "an element found before a patch can still be used", %{session: session, url: url} do
      button = session |> connected(url, "/") |> find(css("#inc"))

      Element.click(button)
      assert_has(session, css("#count", text: "Count: 1"))
      Element.click(button)
      assert_has(session, css("#count", text: "Count: 2"))
    end

    test "hooks run and push events", %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> assert_has(css("#hook", text: "Hook mounted"))
      |> assert_has(css("#hook-ack", text: "Hook acknowledged"))
    end

    test "phx-window-keydown", %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> send_keys(["x"])
      |> assert_has(css("#last-key", text: "Last key: x"))
    end

    test "JS commands show and hide elements", %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> refute_has(css("#panel", text: "Panel content"))
      |> click(button("Show panel"))
      |> assert_has(css("#panel", text: "Panel content"))
      |> click(button("Hide panel"))
      # LiveView applies JS.hide asynchronously and refute_has does not wait.
      |> assert_has(css("#panel", visible: false))
    end
  end

  describe "forms" do
    test "phx-change sees typed text, email, select, checkbox and textarea",
         %{session: session, url: url} do
      session
      |> connected(url, "/form")
      |> fill_in(text_field("Name"), with: "Ada Lovelace")
      |> assert_has(css("#changed", text: "Changed: Ada Lovelace|"))
      |> fill_in(css("#email"), with: "ada@example.com")
      |> assert_has(css("#changed", text: "|ada@example.com|"))
      |> click(css("#color option[value='blue']"))
      |> assert_has(css("#changed", text: "|blue|"))
      |> click(css("#agree"))
      |> assert_has(css("#changed", text: "|true|"))
      |> fill_in(css("#bio"), with: "First line\nSecond line")
      |> assert_has(css("#changed", text: "First line Second line"))
    end

    test "clear triggers phx-change", %{session: session, url: url} do
      session
      |> connected(url, "/form")
      |> fill_in(text_field("Name"), with: "Ada")
      |> assert_has(css("#changed", text: "Changed: Ada|"))
      |> clear(text_field("Name"))
      |> assert_has(css("#changed", text: "Changed: |"))
    end

    test "phx-submit by button", %{session: session, url: url} do
      session
      |> connected(url, "/form")
      |> fill_in(text_field("Name"), with: "Grace")
      |> fill_in(css("#email"), with: "grace@example.com")
      |> click(button("Save"))
      |> assert_has(css("#submitted", text: "Submitted: Grace|grace@example.com|red|false|"))
    end

    test "phx-submit by pressing enter", %{session: session, url: url} do
      session
      |> connected(url, "/form")
      |> fill_in(text_field("Name"), with: "Grace")
      |> send_keys([:enter])
      |> assert_has(css("#submitted", text: "Submitted: Grace|"))
    end
  end

  describe "navigation" do
    test "patch links update the page without a reload", %{session: session, url: url} do
      session = connected(session, url, "/nav")

      {ms, session} = timed(fn -> click(session, link("Patch to page 2")) end)

      assert_has(session, css("#page", text: "Page 2"))
      assert current_path(session) == "/nav"
      assert current_url(session) =~ "page=2"
      assert ms < 2_000
    end

    test "navigate links mount the new LiveView", %{session: session, url: url} do
      session = connected(session, url, "/nav")

      {ms, session} = timed(fn -> click(session, link("Navigate to other")) end)

      session
      |> assert_has(css("#from", text: "From: navigate"))
      |> assert_has(css("#other-status", text: "Connected"))

      assert current_path(session) == "/other"
      # The driver's popup emulation must leave LiveView's links alone.
      assert length(window_handles(session)) == 1
      assert ms < 2_000
    end

    test "push_patch from the server", %{session: session, url: url} do
      session
      |> connected(url, "/nav")
      |> click(button("Push patch"))
      |> assert_has(css("#page", text: "Page server"))

      assert current_url(session) =~ "page=server"
    end

    test "push_navigate from the server", %{session: session, url: url} do
      session
      |> connected(url, "/nav")
      |> click(button("Push navigate"))
      |> assert_has(css("#from", text: "From: push_navigate"))
      |> assert_has(css("#other-status", text: "Connected"))

      assert current_path(session) == "/other"
    end

    test "redirect from an event loads the new page", %{session: session, url: url} do
      session
      |> connected(url, "/")
      |> click(button("Redirect"))
      |> assert_has(css("#from", text: "From: redirect"))
      |> assert_has(css("[data-phx-main].phx-connected"))

      assert current_path(session) == "/other"
    end

    test "navigating back and forth keeps the socket connected",
         %{session: session, url: url} do
      session
      |> connected(url, "/nav")
      |> click(link("Navigate to other"))
      |> assert_has(css("#other-status", text: "Connected"))
      |> click(link("Back to nav"))
      |> assert_has(css("#page", text: "Page 1"))
      |> click(button("Push patch"))
      |> assert_has(css("#page", text: "Page server"))
    end
  end

  describe "uploads" do
    @tag :tmp_dir
    test "live_file_input uploads a file", %{session: session, url: url, tmp_dir: dir} do
      path = Path.join(dir, "notes.txt")
      File.write!(path, "uploaded through lightpanda\n")

      session
      |> connected(url, "/upload")
      |> attach_file(css("input[type=file]"), path: path)
      |> assert_has(css(".entry", text: "Selected: notes.txt"))
      |> click(button("Upload"))
      |> assert_has(css(".uploaded", text: "Uploaded notes.txt: uploaded through lightpanda"))
    end
  end
end
