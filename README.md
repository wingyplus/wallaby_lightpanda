# WallabyLightpanda

A [Wallaby](https://github.com/elixir-wallaby/wallaby) driver for the
[Lightpanda](https://lightpanda.io) headless browser.

The driver starts `lightpanda serve` and controls it over the Chrome DevTools
Protocol (CDP). Each Wallaby session gets its own CDP connection, and
Lightpanda gives every connection its own browser, so concurrent sessions never
share cookies or storage. No Chrome or chromedriver is needed.

## Installation

```elixir
def deps do
  [
    {:wallaby_lightpanda, "~> 0.1.0", only: :test}
  ]
end
```

Download the browser. The task comes with the dependency, so run it in the
environment the dependency is available in:

```console
$ MIX_ENV=test mix lightpanda.install --if-missing
```

The binary goes to `_build/lightpanda/<version>/lightpanda`. Without
`--if-missing` the task always downloads, replacing the installed binary.
`--version` picks another release. On CI, run the task before `mix test`.

Tell Wallaby to use the driver:

```elixir
# config/test.exs
config :wallaby, driver: WallabyLightpanda
```

Then use Wallaby as usual, including `Wallaby.Feature` and the Ecto SQL
sandbox: the sandbox metadata is sent in the user agent, as with the Chrome
driver.

## Configuration

```elixir
config :wallaby, :lightpanda,
  # Use an existing binary instead of the one installed by the mix task.
  # LIGHTPANDA_PATH and `lightpanda` in PATH are also looked up.
  path: "/usr/local/bin/lightpanda",
  # Release installed by `mix lightpanda.install`.
  version: "1.0.9",
  # Where `mix lightpanda.install` puts binaries.
  install_dir: "_build/lightpanda",
  # Sub-resources Lightpanda loads (see `lightpanda help serve`).
  load_resources: ["stylesheet", "iframe"],
  # Lightpanda's own log level ("debug", "info", "warn", "error", "fatal").
  log_level: "error",
  # Viewport of new sessions.
  window_size: [width: 1280, height: 800],
  # Milliseconds to wait for a page load started by an action.
  page_load_timeout: 10_000,
  # Extra arguments for `lightpanda serve`.
  args: []
```

`Wallaby.start_session/1` also accepts `:window_size`, `:metadata` and
`:user_agent`. Lightpanda refuses user agents that contain `Mozilla`.

## What works

The driver implements every `Wallaby.Driver` callback, plus the mouse, touch,
window, frame, file upload and screenshot functions Wallaby calls on its
drivers. JavaScript errors raise `Wallaby.JSError` and `console` output is
written to the `:js_logger` device, as with the Chrome driver.

Some behaviours are emulated in the driver, because Lightpanda 1.0.9 handles
them differently from Chrome:

- **Dialogs** are answered before they open, through
  `LP.handleJavaScriptDialog`, because Lightpanda never blocks on them.
- **New windows** (`window.open`, links with a `target`) are not reported by
  Lightpanda over CDP. The driver intercepts them and opens the URL as a new
  page, so `window_handles/1` and `focus_window/2` work. `window.open`
  returns `null`, so a popup cannot talk to its opener.
- **Option clicks** select the option and fire `input` and `change` on the
  `<select>`.
- **Email and URL inputs** receive typed text in one insertion, because
  Lightpanda sanitizes them on every keystroke and would drop spaces.

## Phoenix LiveView

LiveView pages connect over their WebSocket and stay connected. The suite in
`integration_test/lightpanda/live_view_test.exs` runs a Phoenix 1.8 /
LiveView 1.2 application through the driver and covers:

- the connection, and server pushes that arrive without a browser action;
- the session's `BeamMetadata` in the socket's user agent, so
  `get_connect_info(socket, :user_agent)` works with the Ecto SQL sandbox;
- `phx-click`, hooks, `phx-window-keydown` and `JS.show`/`JS.hide`;
- `phx-change` and `phx-submit` with text, email, select, checkbox and
  textarea fields, `clear`, and submitting by button or Enter;
- patch and navigate links, `push_patch`, `push_navigate` and `redirect`;
- `live_file_input` uploads;
- loading the client from deferred `<head>` scripts, as `mix phx.new` does.

As in any browser, LiveView applies `JS` commands asynchronously. Wait for
the result with `assert_has` (for example `assert_has(css("#panel", visible:
false))`): `refute_has` fails as soon as it finds the element instead of
waiting for it to go away. Likewise, wait for `[data-phx-main].phx-connected`
before interacting with a page you just visited, or an early click can race
the socket join, as with any browser.

## Limitations

Lightpanda does not render pages. Element sizes and positions come from an
approximate layout (it ignores inherited `line-height`, for example), pages do
not scroll, and screenshots are approximations. Tests that check pixel
positions will see different values than in Chrome. Window positions are
recorded but have no effect.

## Testing

The integration suite in `integration_test/` is Wallaby's own, taken from
Wallaby v0.31.0 (MIT, see `integration_test/WALLABY_LICENSE.md`). It runs the
cases every driver has to pass, plus the extra cases Wallaby runs for Chrome.

```console
$ mix lightpanda.install --if-missing
$ mix test
```

Every case Wallaby requires of all drivers passes. Of the Chrome extras, eight
tests that assert exact pixel coordinates or scrolling are tagged `:layout`
and excluded, for the layout reasons above. Run them anyway with
`mix test --include layout`.
`integration_test/lightpanda/driver_test.exs` holds this driver's own cases.
