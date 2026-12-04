# IME input in a terminal pane (macOS)

Use the system input source normally. mlrex underlines marked text at the
terminal cursor; macOS draws the candidate list beside that cell (it may flip
the list above the cursor near the screen edge). Choosing a candidate sends
only the committed UTF-8 text to the terminal program. The program controls
whether to echo it. The underline is temporary: it is not terminal output,
scrollback, selection, or part of a saved session.

## Verify

From the repository root:

```sh
eval "$(opam env)"
dune build
python3 test/test_ime.py
```

The automated check uses SDL's dummy video driver, window-scoped editing
and commit events, and a raw-mode PTY child. It reads **SDL's stored input
area** (not just mlrex's computed rectangle), checks the inline overlay
against it, and compares the exact bytes received by the child. It covers
VT cursor movement, wide CJK commits, split/floating pane and tab focus,
selection keys, cancellation, and ordinary keys after composition.
It does not open a native candidate panel.

**Check the native panel on a logged-in Mac:**

1. Start `_build/default/src/main.exe`. Inside an mlrex pane, run
   `python3 /path/to/mlrex/test/test_ime.py --manual`. This raw-mode probe
   shows the actual PTY bytes without shell line editing or local echo. An
   ordinary `A` should add `41`. Tab moves the terminal cursor between two
   positions; Ctrl-C restores the terminal and exits the probe.
2. Switch to Chinese Pinyin and compose `nihao`. Check that the marked text
   starts on the cursor and that the system candidates appear there, **not**
   at the window origin, prompt start, or left edge of the pane. Use Backspace,
   arrows and Space/number keys to edit or select a candidate. While text is
   still marked, these keys should not add `7f`, escape sequences or a space to
   the byte log. Choose `你好`; the new bytes should be `e4 bd a0 e5 a5 bd`
   exactly once. Return used to confirm a candidate must **not** also add `0d`;
   Return after composition ends should add `0d`.
3. Repeat with Japanese Hiragana/Kanji conversion and Korean 2-Set/Hanja,
   using each input source's normal selection keys. Some IMEs commit a clause
   or syllable while starting another, and some do not show a list until
   conversion is requested. Only those committed parts should add bytes.
   Cancel an uncommitted composition; its underline should disappear without
   sending the marked text or Escape.
4. Press Tab in the probe and compose again. Repeat in a right/bottom split
   and a floating pane, after changing font size (⌘+ / ⌘−), and after moving or
   resizing the window. Where available, move between Retina and non-Retina
   displays. The panel should remain at the active cell without a titlebar
   or scale-factor offset. With another pane producing output, its cursor
   must not move the active candidate panel. Click a different pane during
   uncommitted composition: the old underline must not follow; ordinary
   typing and a fresh composition should work in the new pane.

## How the anchor and input work

* `Lui_sdl3` already wraps `SDL_StartTextInput` and `SDL_SetTextInputArea`
  (SDL3's window-scoped equivalent of SDL2's `SDL_SetTextInputRect`). It
  delivers `Text_editing` and `Text_input` separately. `Lui_window` already
  provides a shaped caret and marked-text handling for **editable fields**.
  A terminal is a grid of painted runs, not one of those fields.
* mlrex uses the **presented grid** in the focused pane. Its device-pixel
  rectangle is divided by the window's backing scale once. To this origin in
  logical window points it adds `round(column × cell advance)` and the
  viewport cursor row times the line height. It passes the cell rectangle
  itself, with `cursor=0`: SDL's Cocoa responder uses the rectangle's `x`,
  not the separate cursor offset. Neither a screen origin nor a second
  titlebar inset is added. Scrollback anchors to the grid edge if the cursor
  is offscreen; starting composition returns to the live screen.
* The driver refreshes the area after layout/paint and on focus changes.
  An unfocused window cannot overwrite Cocoa's shared field-editor anchor.
  Moving a marked caret also invalidates Cocoa's cached character coordinates,
  so repositioning does not depend on another keystroke.
* SDL 3.4.20's [Cocoa keyboard backend](https://github.com/libsdl-org/SDL/blob/release-3.4.20/src/video/cocoa/SDL_cocoakeyboard.m)
  calls `interpretKeyEvents:` first. Both `setMarkedText:` and `unmarkText`
  clear the pending raw key; `insertText:` unmarks before emitting committed
  UTF-8. mlrex ignores any remaining key-downs while marked, and an empty
  editing report clears **only the overlay**, not the next commit. There is
  no timer that could swallow the user's next Return.
* The overlay shows the marked string on one line, clipped at the grid edge;
  it does not draw the IME's clause selection, expose shell text for
  reconversion, or implement a second candidate picker.
