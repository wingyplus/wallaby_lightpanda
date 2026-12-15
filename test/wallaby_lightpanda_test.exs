defmodule WallabyLightpandaTest do
  use ExUnit.Case, async: true

  alias WallabyLightpanda.{Installer, Keys}

  test "the installer knows the asset for this platform" do
    assert {:ok, "lightpanda-" <> _} = Installer.asset_name()
  end

  test "the driver finds the browser binary" do
    assert {:ok, path} = Installer.find_binary()
    assert File.exists?(path)
  end

  describe "Keys.events/1" do
    test "types characters" do
      assert [
               %{type: "keyDown", key: "a", text: "a"},
               %{type: "keyUp", key: "a"}
             ] = Keys.events(["a"])
    end

    test "maps special keys" do
      assert [%{type: "keyDown", key: "Enter", text: "\r"}, %{type: "keyUp", key: "Enter"}] =
               Keys.events([:enter])

      assert [%{type: "rawKeyDown", key: "Backspace"}, %{type: "keyUp"}] =
               Keys.events([:backspace])
    end

    test "types quotes, backslashes and newlines" do
      typed =
        [~s(say "hi\\"), "a\nb"]
        |> Keys.events()
        |> Enum.filter(&(&1.type == "keyDown"))
        |> Enum.map(& &1.text)

      assert typed == ~w(s a y) ++ [" ", "\"", "h", "i", "\\", "\"", "a", "\r", "b"]
    end

    test "holds modifiers until the end" do
      assert [
               %{type: "rawKeyDown", key: "Shift", modifiers: 8},
               %{type: "keyDown", key: "A", text: "A", modifiers: 8},
               %{type: "keyUp", key: "A"},
               %{type: "keyUp", key: "Shift", modifiers: 0}
             ] = Keys.events([:shift, "a"])
    end
  end
end
