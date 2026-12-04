# Terminal and pane input changes

## Wave 2 / Wave 3

### Terminal behavior

* A wheel notch moves three rows in the pane under the pointer. SDL wheel
  values are fractional **notches**, not pixel or row counts; remainders are
  retained per pane. Scrolling up moves toward older output.
* Typing, special keys that send PTY bytes, and pasting clear the focused
  selection and return to the live screen. Shell output itself does not
  force a scroll to bottom. ⌘A selects the focused terminal's entire screen
  and scrollback. Drag past the top/bottom row to continue selecting every
  250 ms; release stops it. A column-count change clears selections because
  it can reflow the grid.
* Programs enabling mouse tracking receive encoded press, release, motion
  (as requested by their tracking mode), and wheel events instead of local
  text gestures or menus. Hold Shift **when starting the gesture** to select
  locally. ⌘V and Paste wrap clipboard text in `ESC[200~` / `ESC[201~` only
  in DEC mode 2004; inner ESC bytes are removed in this mode. A partial
  nonblocking PTY write now queues the unsent suffix.
* Outside app mouse mode, ⌘-click an OSC8 link to open its URI. HTTP, HTTPS
  and mailto go directly to the OS handler; other absolute URI schemes
  require confirmation. Bare paths and control characters are not accepted.
* Exited shells leave their text visible with an exit notice. A keypress
  closes the focused exited pane rather than passing through to its
  replacement. Closing the last tab still creates a fresh shell.

### Pane and strip geometry

* Pane content starts below a 22-point title/status header. The terminal grid
  and PTY size exclude the header and card insets. For example, the first
  grid starts at `(16,72)` in an unsplit window rather than `(16,50)`.
  Hover the header for split-right, split-down, zoom and close controls.
* Tab widths are measured from their labels (64–214 points). Crowded strips
  compress, then page with ‹/› when even the minimum widths will not fit.
  Automation must not assume a fixed tab stride. Press selects a tab; drag
  its center past a neighbor's midpoint to reorder. ⌘1…9 selects that
  one-based tab number; missing tabs are ignored.
* Hovering a divider shows its resize cursor and handle. Double-click resets
  just that split to 50:50. Secondary click opens a pane- or tab-specific
  action menu, unless the terminal program owns the click. Escape or a click
  outside dismisses the menu.

### OCaml bindings

* `Mlterm.row` still uses **viewport** rows. `Mlterm.scrollbar term` is
  `(total_rows, first_visible_row, visible_rows)`. For a persistent range
  convert each endpoint on capture: `screen_y = first_visible_row + view_y`.
  Use `Mlterm.screen_text term sx sy ex ey` (inclusive, absolute) to copy it
  without moving the viewport. The Ghostty formatter joins soft wraps.
* `Mlterm.cell.wide` is no longer always zero: `0` narrow, `1` wide glyph,
  `2` continuation, `3` padding before a wrapped wide glyph. For example,
  `a猫b` has cell tags `[0; 1; 2; 0]`. Reserve two columns for the wide
  glyph, skip its continuation, and reserve one blank column for tag `3`.
  Tags `2` and `3` have empty `text`.
* `Mlterm.mouse_encode` keeps its existing signature. Use the new
  `Mlterm.mouse_tracking term` to distinguish “tracking disabled” from “the
  active tracking mode suppressed this particular event.” `Mlterm.paste_text
  term s` applies the bracketed paste rule. `Mlterm.Pty.write_from fd bytes
  offset` writes from an offset and returns the number written; old `write`
  is unchanged.

### Verification and scripts

Existing `MLREX_SCRIPT` actions remain valid. Additional comma-separated
actions include `cmd:1`, `cmd:a`, `rename,type:Build,enter`, `escape`,
`move:X:Y`, `press:X:Y`, `double:X:Y`, `shift-press:X:Y`, `cmd-move:X:Y`, `cmd-press:X:Y`, `up:X:Y`,
`right:X:Y`, `right-up:X:Y`, `wheel:0.25`, and `wait`. Coordinates are
logical window points. `inspect` prints named layout rectangles and the
focused selection; `probe:PREFIX` prints matching text run rectangles.
Use these diagnostics only with content suitable for logging.
Headless terminal copy/paste uses an isolated in-memory clipboard, and link
activation logs the requested URI rather than launching an OS handler.

```sh
eval "$(opam env)"
dune build
DYLD_LIBRARY_PATH="$PWD/lib" _build/default/test/test_term.exe
python3 test/test_wave23.py
```
