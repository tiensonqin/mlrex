# Terminal and pane input changes

## Floating panes

**⌥⌘Return** moves the focused terminal between tiles and a floating card
in the same tab. The original PTY, process and scrollback move with it.
Docking splits the tiled root to the right, or fills an empty root. You
can float the only tile; no replacement shell is spawned. **New Floating
Pane** starts a *new* shell instead. The palette also has **Float Pane**,
**Dock Pane**, **Minimize Pane**, **Minimize All Floating Panes**, and
**Restore All Floating Panes**. “All” operates on the active tab only;
**⌃⌥⌘Return** is the shortcut for minimizing all its floating panes.

* Click a card to focus it and bring it above other cards. Drag its title
  to move it; enough of the header stays reachable to drag it back.
  Floating headers offer dock, minimize and close. The tiled header now
  also offers float. Card edges do not resize panes in this release.
* **⌥⌘M** minimizes the focused floating pane. Its titled capsule sits
  above the cards at the bottom left. Click the capsule to restore its
  saved position and dimensions. The hidden shell keeps running at its
  last terminal size. With every pane minimized and no tiles, typing is
  ignored until a pane is restored or created.
* Closing a floating pane and undoing with **⇧⌘T** opens a fresh shell in
  the remembered local directory, at the same floating position and size.
  As with tiled undo-close, this is not process or scrollback recovery.

### Session compatibility

Tile-only saves still use version 1; **no migration is needed** to open an
existing session. A save containing floating panes uses `"version": 2` so
older builds reject it rather than silently discarding terminals. A tab's
optional `floating` array contains normal pane IDs and optional `cwd` plus
the **restored**, not capsule, geometry. `x` and `y` are logical pixels
from the content overlay's upper-left corner, **below** the tab strip.
`layer` controls stacking; the stack is independent of array order.
`tree` may be `null` if the tab contains only floating panes. `focus: 0`
means no visible terminal. Dock-in-flight saves the destination tiled tree.

For example, to float pane 2 from the version-1 example below, change the
session version to 2 and replace that tab with:

```json
{
  "title": "Build", "focus": 2, "zoom": 0,
  "tree": {"pane": 1, "cwd": "/tmp"},
  "floating": [{"pane": 2, "x": 32, "y": 24, "width": 520, "height": 360,
                "layer": 1, "minimized": false}]
}
```

### Automation

`MLREX_SCRIPT` now accepts `newfloat`, `float`, `dock`, `minimize`,
`restore` (first minimized capsule in the tab), `minimizeall`, `restoreall`,
`cmd-alt-enter` and `cmd-alt-m`. For example, `float,minimize,restore,dock`
round-trips the initial shell without creating another. `inspect` reports
model geometry and the presented `floating-ID` rectangle (window coordinates,
including the strip). For headless motion tests, `MLREX_SCRIPT_STEP=2`
advances two 60 Hz frames between actions instead of the default 20.
Run `python3 test/test_floating.py` after `dune build` to verify.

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

## Wave 4 / Wave 5

### Find in the focused pane

⌘F opens a search field over the pane's upper-right grid corner, below the
header. Typing or pasting changes the query; the counter starts at the
oldest match. Search covers retained history, including soft wraps. ASCII
letters match case-insensitively; other text matches literally. All visible
hits are highlighted, with a distinct color for the current one. Return/↓/⌘G
select the next match, Shift-Return/↑/⇧⌘G the previous one; navigation
wraps and scrolls as needed. Escape or × closes Find. Changing panes closes
the field. ⌘A (or ⌘F again) selects the query for replacement; ⌘C copies
that selection. Find does not resize the PTY or move the header. Mouse-mode
programs receive no clicks on the search controls, and query text and
navigation keys do not reach the shell. Outside the bar the existing pane,
divider, tab, selection and mouse-report routing still apply.

### Persistent session and launch behavior

Previously every launch started fresh. A normal launch or `--restore`
now loads `~/.mlrex/session.json` when available; otherwise `--windows`,
`--width` and `--height` still describe the initial layout. On window close
the snapshot represents the remaining windows; closing the **last** window
saves that window before destroying it. Quitting saves all open windows.
**Save Session** and **Restore Session** in the palette use the same
process-wide file. Restore starts fresh shells and replaces current shells;
it does **not** resume programs, restore selections, or replay commands.
Scrollback is not saved: text alone cannot restore VT grid attributes, soft
wraps and alternate-screen state. The session contains local paths and tab
names; new state directories and files are private to the user. Writes use
a same-directory temp file and rename.

Example version-1 session (pane numbers are references within a saved tab,
not runtime IDs for automation):

```json
{
  "version": 1,
  "focused_window": 0,
  "windows": [{
    "width": 900, "height": 600, "active": 0,
    "tabs": [{
      "title": "Build", "focus": 2, "zoom": 0,
      "tree": {"split": "right", "ratio": 0.65,
               "first": {"pane": 1, "cwd": "/tmp"}, "second": {"pane": 2}}
    }]
  }]
}
```

Window/tab order is array order. Window dimensions are logical points;
`active` and optional `focused_window` are zero-based. `"right"` means
left/right children, `"down"` means top/bottom, and `ratio` belongs to the
first child. The saved ratio is the target, not an animation frame.
`zoom: 0` means no zoom. `title` is the user rename (empty means derive it
from the new shell). Local `file://` OSC 7 paths are percent-decoded. Without
a known local absolute directory the leaf can omit `cwd`; missing or
unusable directories fall back to normal shell startup. An invalid or newer
session does not replace live windows; at startup mlrex opens a fresh layout
and avoids overwriting the bad file automatically. Use **Save Session** to
replace it explicitly and resume automatic saves. Decoding is bounded to
4 MiB per file, 8 windows and 512 panes. To keep a test isolated, put
`MLREX_HOME` in a new temporary directory instead of changing or deleting
the user's session.

### Prompt and desktop events

In zsh, mlrex now appends `preexec`/`precmd` hooks rather than replacing the
user's `preexec`. Other shells may emit `OSC 133;C` at command start, `OSC
133;A` at the next primary prompt, and local OSC 7 URIs for cwd tracking.
A background pane that reaches a prompt after at least eight seconds of PTY
output silence during its command can send a macOS notification with the
tab label and recent output. Short/background noise without prompt markers
doesn't suffice. OSC 9 and `OSC 777;notify;TITLE;BODY` requests can notify
without the silence interval. Both paths skip the focused pane and share
one 30-second cooldown **per pane**. For example, emit
`printf '\033]777;notify;Build;Tests passed\007'` from a background job.
Notification text is passed to `/usr/bin/osascript` as data; actual display
depends on macOS notification permissions and Focus settings. Headless mode
logs the title and body instead of contacting Notification Center.

### Settings, bindings and automation

* See [config.md](config.md) for the optional startup settings and theme
  command. No config changes are needed to keep Menlo 13, the native
  scrollback budget and dark theme.
* `Mlterm.Pty.spawn ~shell ~cols ~rows` is unchanged. To start directly
  in a local directory, use `Mlterm.Pty.spawn_in ~shell ~cols ~rows
  ~cwd:"/tmp"`, **not** a later injected `cd` command. The directory change
  only affects the child. Undo Close uses the same mechanism, and its stack
  belongs to the window where a pane was closed. Backspace in Find and in
  the command/rename palette removes a UTF-8 code point rather than one byte.
* After `Mlterm.create`, optionally call `Mlterm.set_scrollback_lines t
  10000`. After `Mlterm.write`, `let prompts, title, body =
  Mlterm.take_effects t` retrieves and clears the accumulated effects. The
  sequence contains `C` (command start) / `A` (primary prompt); the two
  strings hold the latest desktop request, or `("", "")`. Copies are
  bounded (64 prompt events, 255 title bytes, 1023 body bytes). Consumers
  that don't need these events need not change.
* For alternate window drivers: replace `Terminal_app.create backend` with
  `Terminal_app.create backend (Terminal_app.initial ())` **per window**.
  `pump_global ~now ~models ~focused ()` takes a monotonic time in seconds,
  the current window models and the focused model option. On native focus
  loss pass `None`; on close call `dispose_model` for that window only.
  A replacement `Terminal_app.desktop` record must now supply
  `notify : string -> string -> unit`; e.g. `notify = (fun _ _ -> ())`
  for a silent test driver.
* Additional `MLREX_SCRIPT` actions include `cmd:f,type:needle,enter,shift-enter,escape`,
  `closewindow` (normal window close), and `advance:8` (headless notification
  clock only, seconds). `inspect` now reports settings and, while Find is
  open, query, match number/count, and native range count. `style:PREFIX`
  augments `probe:PREFIX` with background and font. Only log non-sensitive
  test content. Run `python3 test/test_wave45.py` after the build for an
  isolated end-to-end check including real zsh CWD and completion hooks.
