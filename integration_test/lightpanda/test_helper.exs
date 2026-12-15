# Tests tagged `:layout` assert pixel positions and scrolling that only a
# rendering browser produces. Lightpanda's layout is approximate (it ignores
# inherited `line-height`, so the touch fixture's first line is 20px tall
# instead of Chrome's 16px) and pages do not scroll. The touch events
# themselves fire; only the coordinates differ. Run them with
# `mix test --include layout`.
ExUnit.configure(exclude: [pending: true, layout: true])

# Load support files
Code.require_file("../support/test_server.ex", __DIR__)
Code.require_file("../support/pages/index_page.ex", __DIR__)
Code.require_file("../support/pages/page_1.ex", __DIR__)
Code.require_file("../support/session_case.ex", __DIR__)
Code.require_file("../support/helpers.ex", __DIR__)
Code.require_file("../support/settings_test_helpers.ex", __DIR__)
Code.require_file("../support/test_workspace.ex", __DIR__)

{:ok, server} = Wallaby.Integration.TestServer.start()
Application.put_env(:wallaby, :base_url, server.base_url)

Code.require_file("../live_app/live_app.ex", __DIR__)
Application.put_env(:wallaby_lightpanda, :live_url, WallabyLightpanda.LiveApp.start())

ExUnit.start()
