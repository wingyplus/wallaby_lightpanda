defmodule WallabyLightpanda.Keys do
  @moduledoc false
  # Turns Wallaby key lists (strings and atoms such as `:enter`) into
  # `Input.dispatchKeyEvent` parameters.
  #
  # Modifier keys (`:shift`, `:control`, `:alt`, `:command`) stay pressed
  # until `:null` or the end of the key list, as in WebDriver.

  import Bitwise

  # codepoint => {key, code, windowsVirtualKeyCode, text}
  @special %{
    0xE003 => {"Backspace", "Backspace", 8, nil},
    0xE004 => {"Tab", "Tab", 9, nil},
    0xE005 => {"Clear", "NumpadEqual", 12, nil},
    0xE006 => {"Enter", "Enter", 13, "\r"},
    0xE007 => {"Enter", "Enter", 13, "\r"},
    0xE00B => {"Pause", "Pause", 19, nil},
    0xE00C => {"Escape", "Escape", 27, nil},
    0xE00D => {" ", "Space", 32, " "},
    0xE00E => {"PageUp", "PageUp", 33, nil},
    0xE00F => {"PageDown", "PageDown", 34, nil},
    0xE010 => {"End", "End", 35, nil},
    0xE011 => {"Home", "Home", 36, nil},
    0xE012 => {"ArrowLeft", "ArrowLeft", 37, nil},
    0xE013 => {"ArrowUp", "ArrowUp", 38, nil},
    0xE014 => {"ArrowRight", "ArrowRight", 39, nil},
    0xE015 => {"ArrowDown", "ArrowDown", 40, nil},
    0xE016 => {"Insert", "Insert", 45, nil},
    0xE017 => {"Delete", "Delete", 46, nil},
    0xE018 => {";", "Semicolon", 186, ";"},
    0xE019 => {"=", "Equal", 187, "="},
    0xE01A => {"0", "Numpad0", 96, "0"},
    0xE01B => {"1", "Numpad1", 97, "1"},
    0xE01C => {"2", "Numpad2", 98, "2"},
    0xE01D => {"3", "Numpad3", 99, "3"},
    0xE01E => {"4", "Numpad4", 100, "4"},
    0xE01F => {"5", "Numpad5", 101, "5"},
    0xE020 => {"6", "Numpad6", 102, "6"},
    0xE021 => {"7", "Numpad7", 103, "7"},
    0xE022 => {"8", "Numpad8", 104, "8"},
    0xE023 => {"9", "Numpad9", 105, "9"},
    0xE024 => {"*", "NumpadMultiply", 106, "*"},
    0xE025 => {"+", "NumpadAdd", 107, "+"},
    0xE026 => {",", "NumpadComma", 108, ","},
    0xE027 => {"-", "NumpadSubtract", 109, "-"},
    0xE028 => {".", "NumpadDecimal", 110, "."},
    0xE029 => {"/", "NumpadDivide", 111, "/"}
  }

  # codepoint => {key, code, keyCode, modifier bit}
  @modifiers %{
    0xE008 => {"Shift", "ShiftLeft", 16, 8},
    0xE009 => {"Control", "ControlLeft", 17, 2},
    0xE00A => {"Alt", "AltLeft", 18, 1},
    0xE03D => {"Meta", "MetaLeft", 91, 4}
  }

  @null 0xE000

  # Wallaby's key atoms (see `Wallaby.Helpers.KeyCodes`), as WebDriver
  # codepoints.
  @atoms %{
    null: 0xE000,
    cancel: 0xE001,
    help: 0xE002,
    backspace: 0xE003,
    tab: 0xE004,
    clear: 0xE005,
    return: 0xE006,
    enter: 0xE007,
    shift: 0xE008,
    control: 0xE009,
    alt: 0xE00A,
    pause: 0xE00B,
    escape: 0xE00C,
    space: 0xE00D,
    pageup: 0xE00E,
    pagedown: 0xE00F,
    end: 0xE010,
    home: 0xE011,
    left_arrow: 0xE012,
    up_arrow: 0xE013,
    right_arrow: 0xE014,
    down_arrow: 0xE015,
    insert: 0xE016,
    delete: 0xE017,
    semicolon: 0xE018,
    equals: 0xE019,
    num0: 0xE01A,
    num1: 0xE01B,
    num2: 0xE01C,
    num3: 0xE01D,
    num4: 0xE01E,
    num5: 0xE01F,
    num6: 0xE020,
    num7: 0xE021,
    num8: 0xE022,
    num9: 0xE023,
    multiply: 0xE024,
    add: 0xE025,
    seperator: 0xE026,
    subtract: 0xE027,
    decimal: 0xE028,
    divide: 0xE029,
    command: 0xE03D
  }

  @doc "Returns the list of `Input.dispatchKeyEvent` params for `keys`."
  @spec events([String.t() | atom] | String.t()) :: [map]
  def events(keys) do
    keys
    |> List.wrap()
    |> Enum.flat_map(&to_keys/1)
    |> Enum.reduce({[], []}, &key_events/2)
    |> release_all()
    |> elem(0)
    |> Enum.reverse()
  end

  @doc """
  Replaces runs of plain typed characters (a `keyDown` with text followed by
  its `keyUp`, without modifiers) with `{:insert_text, text}`.
  """
  def coalesce_text(events), do: coalesce(events, nil, [])

  defp coalesce(
         [%{type: "keyDown", text: text, modifiers: 0} = down, %{type: "keyUp"} = up | rest],
         run,
         acc
       )
       when down.key == up.key do
    coalesce(rest, (run || "") <> text, acc)
  end

  defp coalesce([event | rest], nil, acc), do: coalesce(rest, nil, [event | acc])

  defp coalesce([event | rest], run, acc),
    do: coalesce(rest, nil, [event, {:insert_text, run} | acc])

  defp coalesce([], nil, acc), do: Enum.reverse(acc)
  defp coalesce([], run, acc), do: Enum.reverse([{:insert_text, run} | acc])

  defp to_keys(key) when is_atom(key) do
    case Map.fetch(@atoms, key) do
      {:ok, cp} -> [<<cp::utf8>>]
      :error -> raise ArgumentError, "unknown key #{inspect(key)}"
    end
  end

  # A newline in typed text presses Enter, as in WebDriver.
  defp to_keys(text) when is_binary(text) do
    text
    |> String.graphemes()
    |> Enum.map(fn
      "\n" -> <<0xE007::utf8>>
      "\r\n" -> <<0xE007::utf8>>
      grapheme -> grapheme
    end)
  end

  defp to_keys(other), do: to_keys(to_string(other))

  defp key_events(<<cp::utf8>>, {acc, held}) when cp == @null do
    release_all({acc, held})
  end

  defp key_events(<<cp::utf8>>, {acc, held}) when is_map_key(@modifiers, cp) do
    if cp in held do
      {acc, held}
    else
      {key, code, key_code, _bit} = @modifiers[cp]
      held = [cp | held]

      event = %{
        type: "rawKeyDown",
        key: key,
        code: code,
        windowsVirtualKeyCode: key_code,
        modifiers: modifier_mask(held)
      }

      {[event | acc], held}
    end
  end

  defp key_events(<<cp::utf8>>, {acc, held}) when is_map_key(@special, cp) do
    {key, code, key_code, text} = @special[cp]
    mods = modifier_mask(held)
    down_type = if text, do: "keyDown", else: "rawKeyDown"

    down =
      %{type: down_type, key: key, code: code, windowsVirtualKeyCode: key_code, modifiers: mods}
      |> maybe_text(text, held)

    up = %{type: "keyUp", key: key, code: code, windowsVirtualKeyCode: key_code, modifiers: mods}
    {[up, down | acc], held}
  end

  defp key_events(char, {acc, held}) when is_binary(char) do
    mods = modifier_mask(held)
    shift? = 0xE008 in held
    key = if shift?, do: String.upcase(char), else: char
    {code, key_code} = char_code(key)

    down =
      %{type: "keyDown", key: key, code: code, windowsVirtualKeyCode: key_code, modifiers: mods}
      |> maybe_text(key, held)

    up = %{type: "keyUp", key: key, code: code, windowsVirtualKeyCode: key_code, modifiers: mods}
    {[up, down | acc], held}
  end

  # Control/Meta chords do not type text.
  defp maybe_text(event, nil, _held), do: event

  defp maybe_text(event, text, held) do
    if 0xE009 in held or 0xE03D in held, do: event, else: Map.put(event, :text, text)
  end

  defp release_all({acc, held}) do
    {acc, _} =
      Enum.reduce(held, {acc, held}, fn cp, {acc, held} ->
        {key, code, key_code, _} = @modifiers[cp]
        held = List.delete(held, cp)

        event = %{
          type: "keyUp",
          key: key,
          code: code,
          windowsVirtualKeyCode: key_code,
          modifiers: modifier_mask(held)
        }

        {[event | acc], held}
      end)

    {acc, []}
  end

  defp modifier_mask(held) do
    Enum.reduce(held, 0, fn cp, mask -> mask ||| elem(@modifiers[cp], 3) end)
  end

  defp char_code(<<c>> = char) when c in ?a..?z,
    do: {"Key" <> String.upcase(char), c - 32}

  defp char_code(<<c>> = char) when c in ?A..?Z, do: {"Key" <> char, c}
  defp char_code(<<c>> = char) when c in ?0..?9, do: {"Digit" <> char, c}
  defp char_code(" "), do: {"Space", 32}
  defp char_code(_), do: {"", 0}
end
