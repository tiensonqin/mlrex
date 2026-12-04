# Terminal and pane input changes

## Wheel snap targets and floating a strip pane

Horizontal strip and vertical column wheel gestures still pan 1:1. After
200 ms of quiet, the two stops surrounding the release position compete.
Instead of always splitting their distance at 50%, the stop **in the last
direction of movement** wins once the viewport has traversed **20% of
the gap** from the opposite stop. This also applies to the shorter gap
at the end; orthogonal wheel packets do not reverse the bias. Keyboard
focus, peek, and terminal history routing are unchanged.

For example, with 300-point columns, update a script starting at offset 0
to expect `wheel:9:0` (90 points) to settle at 300, not 0; `wheel:5:0`
still settles at 0. If the final stops are 300 and 480, moving back 40
points from 480 settles at 300. Saving during the quiet interval uses the
same destination; existing sessions and configuration require no migration.

Floating a pane now keeps the leading visible content anchored as far as
the remaining strip allows. Detaching an offscreen column to the left no
longer scrolls a second column offscreen. If the removed last column
filled the viewport, the previous column reveals its beginning. Cards
reflow from their painted positions. A 12-point fade softens a text grid
cut by the strip's left edge; it doesn't move the text or take input.

## Pointer feedback and drag release

No configuration, session or terminal protocol migration is required.
Hover and local drag changes can submit immediately on an idle Metal
surface. During a burst, terminal grid reflow from divider motion and
visual invalidations are published for the next admitted frame rather
than once per motion packet. Do not assume a PTY resize or a paint for
every intermediate pixel. SDL button and terminal mouse-report events
remain ordered; tracking applications do not receive invented motion.

The last button-up coordinate now completes a local divider, tab or
selection drag even if it differs from the last motion. For example, in a
640-point window with a balanced split, `press:319:180,up:426:180` now
finishes at 426 without an intervening `move:426:180`. The existing
`press,move,up` sequence still works. Tab close and add targets show the
hand cursor on hover; tab bodies still show the arrow. System cursor
selection is immediate and does not require a redraw.

`MLREX_MOUSE_STATS=1` opts into timestamp and pointer-coordinate logging
(off by default). See [mouse latency](mouse-latency.md) for units,
endpoints and the native benchmark.

## Direct wheel panning and viewport indicators (macOS)

Horizontal strip and tiled-column pans now move one logical point per
precise AppKit scroll point. Previously mlrex applied 48 points per SDL
wheel unit; on a trackpad that amplified motion by **4.8×**. SDL 3.4's
[Cocoa wheel decoder](https://github.com/libsdl-org/SDL/blob/release-3.4.20/src/video/cocoa/SDL_cocoamouse.m#L617-L648)
emits `(-scrollingDeltaX, scrollingDeltaY) × 0.1` for precise input. mlrex
reads the floating-point fields, not the accumulated integer ticks, and
adds `(10 × SDL.x, -10 × SDL.y)` to the appropriate viewport offset.
This respects the system scroll direction without a second inversion.
SDL doesn't expose the precision flag or the gesture phase in its wheel
event. A coarse wheel therefore pans 10 points per SDL unit too; we
don't guess the input device from whether a delta happens to be integral.
Use SDL 3.4 or newer for this mapping: the older 3.2 Cocoa backend uses
AppKit's legacy `deltaX/Y` rather than `scrollingDeltaX/Y`.

Each pan packet interrupts the viewport spring. **200 ms** after the last
pan packet, the viewport springs to a reachable boundary with the
directional bias described above, including the trailing limit when it
lies between two item origins.
The app doesn't generate its own momentum. The bottom edge of an
overflowing strip (or right edge of a scrolling column) now has a
4-point proportional position indicator. It stays visible while there
is overflow and doesn't capture clicks or wheel events.

No configuration or session upgrade is needed. Terminal history and mouse
reports still use **three rows per SDL unit**; Shift-wheel, hover, zoom,
float and palette routing are unchanged. `MLREX_SCRIPT` wheel arguments
remain SDL units: for a 24-point strip pan, replace `wheel:0.5:0` with
`wheel:2.4:0`; a terminal-history `wheel:1` needs no change.

For alternate window drivers, pass `~now` (monotonic seconds) to
`Terminal_app.win_wheel ~now dx dy mods`; the deltas at that boundary are
SDL units. If dispatching `Pan_strip`/`Pan_column` directly, pass a sample
in **logical points**, e.g. `Pan_strip {delta=24.; time=now}`. Service
`Terminal_app.service_pan_deadlines model ~now` before checking for
animation; its return is the next absolute wake time, or infinity.

## Vertical scrolling in a tiled column

In a tiled tab, **Toggle Column Scroll** (⌃⇧S) changes only the focused
column. A column is the largest rectangular subtree containing that pane
and **only** up/down splits, or the pane by itself. For a sidebar, split
right first, then split down within the sidebar. No shells or divider
ratios change. Invoke it again in that column to go back to normal tiles;
invoke it in a different column to transfer scrolling there. A zoomed
pane or floating focus is not a column toggle target. Switching to the
horizontal layout suspends this presentation without discarding it.

* `scroll_row_height` is optional; `0` means the full content height,
  even in a stack below another tile. For example, `"scroll_row_height": 220`
  puts two and a bit rows in a 500-point content area. See [config.md](config.md).
* ⌃⌘↑/↓ focuses adjacent rows. Only the hidden edge of the new row is
  scrolled into view. Leaving the column does not pick a new scroll target.
  Wheel-down over the column pans toward later rows, then settles as
  described above. Neither wheel panning nor snapping moves keyboard focus.
* Shift-wheel over a text grid always uses terminal scrollback. Plain wheel
  over a row's grid uses the usual terminal scrollback/mouse-report routing
  if the viewport is at rest, the pane has history, and the whole row is
  visible (or an oversized row fills the viewport). Use the header to pan
  instead. A floating pane over the column keeps its own wheel events.
  Zoomed tiles, other columns and horizontal-strip gestures are unchanged.

**Session compatibility:** A tab can now include
`"column_scroll": {"pane": 2, "offset": 220}`. `pane` references a tiled
leaf in the existing `tree`, not a floating pane or a column number.
`offset` is a nonnegative Y offset in logical pixels. A settled nearest-edge
offset is preserved exactly, including one between row boundaries; an
in-progress wheel gesture records its snap destination. Restore remaps the
leaf ID to the reattached pane and clamps the offset to the current extent.
If the representative leaves the tree, the first remaining row represents
the column. A missing field means regular tiled division. No session version
bump or server change: older clients ignore the field and drop it when saving.

**Automation:** `ctrl-shift-s` and `shift-wheel:DY` exercise the key and
wheel routers. For example, `MLREX_SCRIPT=split,splitdown,ctrl-shift-s,inspect`
shows the sidebar row IDs, current and target offsets, row and viewport
height; offscreen rows have no mounted grid rectangles.

## Scrolling pane layout

**Toggle Layout** (⌃⇧L, palette, or the **Tiled / Strip** button after **+**)
switches the active tab between the original split tree and a horizontal
strip of fixed-width columns. It moves the existing terminals: shell
processes, histories and floating overlays stay attached. In an existing
tree, left/right branches become adjacent columns; upper/lower branches
stack at the same column origin. Toggling back without editing preserves
the tree and its divider ratios. After a strip edit the tiled counterpart
of the new arrangement uses balanced columns and stacks.

* **Split Right / Left** inserts a column on that side of the focused
  column. **Split Down / Up** inserts a pane below/above the focused pane
  in its stack. ⌘D and ⇧⌘D still split right and down. Use the palette for
  left/up splits: in scrolling mode ⌥⌘←/→ peeks by one column **without
  changing focus**, and ⌥⌘↑/↓ is reserved. Tiled shortcuts are unchanged.
* **Move Pane** with ⌃⇧ plus an arrow (also ⌃⇧⌘ plus an arrow in the strip):
  left/right swaps the entire column, up/down swaps neighbors in one stack.
  The pre-strip app had move-*tab*, not move-*pane*, commands: this
  accepts both their advertised and actual modifier combinations in the strip.
  Existing **Move Tab Left / Right** palette commands and tab dragging
  always reorder tabs. There is no draggable strip divider.
* ⌃⌘ plus an arrow focuses a neighboring column or stack member. Focus
  reveals only the clipped edge of the column; an oversized column shows
  the nearest slice that fits. **Focus Leftmost Column / Focus Rightmost
  Column** select the corresponding *visible* column (including a sliver)
  and center it as far as the strip ends permit.
* Horizontal wheel/trackpad motion over the strip pans it live. After
  200 ms without a pan packet the viewport springs to a nearby column
  boundary or trailing limit as described above. Vertical
  deltas retain the hovered terminal's scrollback/mouse-report behavior.
  Floats remain above the strip and keep both axes of terminal input.
  A zoomed tile fills the window; unzoom to pan the strip.
* A column insertion, close or mode switch moves the panes on the frame
  spring clock; panning alone does not resize a PTY. **Undo Close** restores
  the column/stack slot with a fresh shell in the remembered directory,
  not the killed process. Last-pane tab close keeps its existing behavior.

**Configuration:** `default_layout` defaults to `"tiled"`; set it to
`"scrolling"` for new tabs. `scroll_column_width` defaults to `0` (auto);
see [config.md](config.md) for units, limits and the auto-width formula.
Neither setting changes the identities of restored panes.

**Session migration:** no daemon or protocol update is required. The
additive tab fields keep the version-1/2 `tree` as a complete fallback;
an older reader can open the same panes tiled, but won't preserve strip
settings on its next save. Missing `layout_mode` means `"tiled"` even if
the new-tab default is scrolling. A scrolling tab also has `columns`
(nonempty top-to-bottom stacks ordered left to right; `[]` if all panes
float) and `viewport_offset` in logical pixels, rounded to a column
boundary. Restore clamps it to the current strip extent. `columns` must
reference every tree leaf exactly once and no floating pane.

For example, to use a strip for the existing version-1 `Build` example,
leave `tree`, `focus`, and session IDs untouched and add these tab fields:

```json
{ "layout_mode": "scrolling", "columns": [[1], [2]], "viewport_offset": 0 }
```

**Automation:** `layout` dispatches Toggle Layout; `ctrl-shift-l`,
`focus:left`, `move-pane:down`, `peek:right` and `wheel:DX:DY` exercise
the keyboard/window router. The original `wheel:DY` still works.
`inspect` adds mode, current and target viewport offsets, width and
column/stack IDs. Only visible cards have mounted `pane-ID-grid`
rectangles; offscreen terminals are still running. For example run
`MLREX_SCRIPT=layout,split,split,focus:left,inspect` in headless mode,
or `python3 test/test_scrolling.py` for the isolated regression suite.

## Split animation and idle windows

New splits grow in from the requested edge. The pane viewport follows the
divider, while the terminal gets the destination rows and columns once per
layout change. Direct mouse drags continue to resize the PTY as they move.
When closing a split, the divider disappears as the pane reaches the edge.
The surviving terminal uses the full destination size during that motion.
After eight idle seconds the cursor stays visible and Metal releases spare
drawables. Input and shell output resume blinking. Hidden and minimized
windows release spare drawables and paint again when restored.

## Refresh-paced drawing and Metal statistics

No config, session or daemon protocol change. Visible windows now sample
springs and publish pending PTY output on display opportunities (targeting
the window's reported refresh, up to 120 Hz). Socket reads and key forwarding
still happen on wake; a quiet terminal does not repaint at the target rate.
`MLREX_HEADLESS_HZ=120` selects an 8.33 ms **simulated** step for headless
tests only (integers 1–120; default 60). It does not select a monitor mode.

* `display_stats:` distinguishes Metal's positive drawable timestamp feedback
  from app submissions. For example, where `displayed_frames=0 fps=0.00`
  used to suggest a stopped display, a VM can now report
  `displayed_frames=unavailable fps=unavailable submitted_frames=695 submitted_fps=59.63`.
  Treat `unavailable` as missing, not as a number or an alias for
  `submitted_fps`. Numeric `fps=0.00` remains valid when the counter has
  previously received feedback but did not advance in the sample.
* `frame_clock:` logs the target rate, **not** a measured rate.
  In `LUI_FRAME_STATS=1`, `frame_stats.time_s` is now taken after asynchronous
  Metal submission. `encode_ms` includes the combined render and presentation
  enqueue, and `present_ms` is zero. Scripts timing visible changes should use the
  [compositor probe](frame-pacing.md). `pump_stats` no longer emits fake
  terminal activity for spring motion; for example `activity=1` in an
  echo-only fixture is one received byte, not one animation step.

## Terminal IME input

No config, session, PTY protocol, or input-source migration is required. Marked
text is now a transient pane overlay. The system candidate panel anchors to
the focused cursor cell; composing keys no longer double as terminal control
bytes. For example, Return that confirms `日本` delivers just the committed
UTF-8; a subsequent ordinary Return still delivers `\r`.

In `MLREX_SCRIPT`, `type:TEXT` remains a **commit**. To test a composition,
use `editing:ni,backspace,editing:,type:你,ime-area`; `editing:` clears the
preedit, and `ime-area` reads the logical rectangle back from SDL. `left` and
`backspace` inject ordinary special keys. See [IME verification](ime.md) for
automated and real input-source checks.

## Pane and tab controls

Pane headers and tab controls now use compact icons with a rounded hover
highlight. A minimized pane shows a window icon beside its title. Only the
artwork changed: click regions, action order, reveal rules and accessibility
identifiers are unchanged. For example, scripts that click the trailing close
slot of a tab or restore a `floating-ID` capsule need no changes.

## Native session output wakes the window loop

No configuration, daemon restart or session migration is required for the
readiness fix. A new GUI attached to an existing v1 daemon wakes on readable
pane sockets (and on writable sockets with pending input), including
background tabs. For example, a prompt printed after `sleep 1` no longer
needs a keypress or heartbeat to appear. Key input still goes to the PTY;
there is no local echo. The wake mechanism does not change cursor blink,
reattach or replay and does not run in headless drivers.

For measurements on a logged-in Mac, run `python3 test/bench_input_latency.py`
with permission to post key events. It uses a temporary `MLREX_HOME`, a
private PTY and a real Metal window. `LUI_FRAME_STATS=1` additionally logs
`pump_stats: time_s=… activity=…` after a non-idle terminal pump, on the
same monotonic clock as `frame_stats`. Activity counts output bytes in the
benchmark, and also counts pane exits in the general case. Neither record
contains terminal content. See the
[before/after timings and endpoint](input-latency.md).

### Cursor and device queries during interactive programs

With both a new GUI and daemon, Vim's `CSI 6 n` (cursor position),
`CSI > c` (secondary device attributes) and `CSI ? 12 $ p` (cursor blink
mode) receive numeric replies instead of timing out on a quick exit.
Frozen replay and non-designated live ranges
are display-only. Two views of the same PTY therefore do not answer a query
twice. Queries emitted while detached are not answered on reattach. As
with a closing terminal, losing the designated view before delivery can
lose its reply. If generated input backs up by 1 MiB, a view suppresses
new reports until its queue drains; typed and pasted input are not shed.

Old v1 peers continue unchanged. A reporting client sends `H n(2)` and
waits for `p` **before** creating or attaching a shell. An older daemon
closes that probe; reconnect with `H n(1)` and leave report handling off.
On v2 only, `o s(id) s(bytes)` means parse live output and return numeric
CPR/DA2/DECRPM reports through ordinary `W`; `O` and `R` must never generate
input. For example, a display-only external client can keep sending
`H n(1)`; it need not implement terminal responses. No saved-session
conversion is needed. Let an active v1 daemon finish normally rather
than restarting it and interrupting running PTYs just to enable replies.

## macOS menu shortcuts and command palette

**⌥⌘M** now reaches the focused floating pane without minimizing the app's
windows, including on macOS versions that add **Minimize All** while
dispatching the keystroke. The Window menu keeps its Minimize action but
no longer owns **⌘M**. Use **Window → Minimize** or the yellow window
button to minimize the window itself.
Terminal shortcuts such as **⌘W**, **⌘F**, **⇧⌘P** and **⇧⌘[ / ⇧⌘]** reach
mlrex; unbound native shortcuts such as **⌘H** and **⌘Q** still work.
To exercise the native menu rather than headless input, run
`python3 test/test_macos_menu.py` on a logged-in Mac with PyObjC Quartz
and permission to post keyboard events.

The **⇧⌘P** command palette keeps the query in place and scrolls the results
instead of squeezing all matches into the panel. For example, scroll down
to **Save Session**, or type its name and press Return as before. No
configuration or session-file migration is needed.

## OSC 7577: opt-in cold program resume

No migration is required for existing installations, session JSON, or v1
socket clients. The daemon strips live OSC 7577 sequences (including
invalid reports) before its replay ring; other VT output is unchanged.
`resume_policy` defaults to `"off"`. To opt in, set it to
`"verify-mac-only"` in `config.json` and restart the **session server**.
This starts new PTYs with a private `OSC7577_TOKEN`, never the token from
mlrex's parent. A saved command can execute once when that pane needs a
new shell, **not** on ordinary reattach. For example, a program that
supports OSC 7577 should detect the environment variable and sign its
argv report rather than sending a command to the shell prompt. See
[OSC 7577](osc7577.md) for exact checks, storage, lifecycle and a sender.

Zsh integration now forwards `.zshenv`, `.zprofile`, `.zshrc`, `.zlogin`
and `.zlogout` from the user's `ZDOTDIR` (or `HOME`) so a restored
foreground job can use login configuration and prompt hooks. User files
are sourced on the pane PTY, not evaluated by a background helper.

## Live session server

**Quit and window close now detach, not kill.** On macOS the GUI starts a
detached copy of the same executable, `main.exe --server`. It owns the PTYs,
keeps reading them with no GUI, and serializes access to
`${MLREX_HOME:-$HOME/.mlrex}/server.sock`. You can also run `--server`
directly (no window; runs until shutdown). The socket is mode 0600 and
both ends check the kernel peer UID. Don't remove the socket/lock of a
running server. There is no network listener or password.

* A relaunch reattaches to the **same processes**, including foreground
  programs. Replay feeds the latest 10 MiB of display bytes per shell, in
  order, through a fresh Ghostty terminal at the current size before live
  output. This reconstructs colors, cursor, alternate screen and retained
  history; it is **not** a serialized screen snapshot. Output older than
  the byte cap, modes set only in that lost prefix, and exact reflow across
  historical resizes cannot be guaranteed. Selection, viewport position
  and Find state are local. Replay doesn't repeat desktop notifications.
* Explicitly closing a **pane/tab** still kills its shells. Undo Close is
  still a fresh shell. A naturally exited shell keeps its last output and
  exit overlay until explicitly closed. Socket loss leaves the existing
  display with the same exit overlay, not a silently respawned process.
  **Kill Session Server** in the palette terminates all server shells and
  discards the in-memory rings. Missing sessions start fresh shells in
  their saved directories by default. Only an opted-in, accepted
  [OSC 7577](osc7577.md) report can request a new program after a cold start.
* `session.json` is checkpointed on startup, layout changes and orderly
  shutdown, so a killed GUI doesn't have to run a quit hook. Tile and
  floating leaves gain an optional `session_id`, independent of the local
  integer `pane` used by focus and zoom. For example, an old leaf
  `{"pane":1,"cwd":"/tmp"}` loads as a new shell and is next saved as
  `{"pane":1,"cwd":"/tmp","session_id":"85c13123bcab42d78967704f1758c725"}`.
  Old v1/v2 files still work; adding an ID doesn't require changing the
  version. Older clients ignoring the field can only restore a fresh
  shell and may overwrite the mapping: stop the daemon before downgrading.
* Closing a non-last window now retains its layout in the optional
  `detached_windows` array (same shape as `windows`, version 2); relaunch
  restores open windows first, then detached ones. Closing the last window
  still saves it as an open window. **Save Session** pins a restore point
  for the current run; **Restore Session** uses it, or the checkpoint on
  disk otherwise. A restore reuses matching live sessions and terminates
  current shells excluded from the restored layout. For alternate window
  drivers `Terminal_app.dispose_model` now **detaches** panes.
* The child inherits the daemon's startup environment, with the requested
  executable and launch directory supplied per create. To pick up new
  inherited environment settings, explicitly end the daemon before your
  next launch. Headless runs without `MLREX_HOME` or `--restore` use a
  throwaway server, never the desktop one.

### Local wire format, version 1

Each frame is a big-endian u32 payload length (1…1,048,576), then an ASCII
tag byte and its fields. `n` below is a big-endian u32, `s` is a u32 byte
length and those bytes (binary-safe), `[s]` is a u32 count and that many
strings. IDs are 1–64 ASCII letters, digits, `_` or `-`. Each stream must
first send `H n(version=1)`. No application secret or handshake reply.

| Request | Effect / reply |
|---|---|
| `C s(id) s(cwd) n(cols) n(rows) [s](argv)` | Create if missing, otherwise leave the existing session untouched. `argv[0]` is the absolute executable; a sole executable starts with login-style `argv[0]`. |
| `A s(id)` | Subscribe this stream to one shell; `a s(id) n(cols) n(rows) n(created)` gives its current size and whether this stream just created it. `R s(id) s(bytes)` is frozen replay, followed by `O s(id) s(bytes)` for live output. `X s(id)` follows the final bytes on exit. |
| `W s(id) s(bytes)` / `Z s(id) n(cols) n(rows)` | Write to the PTY / update its size. Use nonzero dimensions up to 65535. |
| `F s(id)` | Append the Clear Screen VT sequence to the display stream, not the shell's input. |
| `D s(id)` / socket EOF | Unsubscribe, without killing the shell. A reader falling more than a full ring behind live output is disconnected rather than blocking the shell. |
| `L` / `P` | Reply `l [s](ids)` (including retained exited sessions) / `p`. |
| `K s(id)` / `Q` | Kill and forget one shell / shut down the server and all its shells. |

For example, after Hello send `C` then `A` with the same ID to attach or
create atomically with respect to competing creates; `A` alone never
spawns. A failed create or unknown attach yields `E s(reason)`; malformed
frames disconnect that peer. The GUI uses one nonblocking subscription
stream per pane for independent replay and input backpressure. The lock
file elects a single socket owner across simultaneous auto-launches.
Run `python3 test/test_persist.py` after `dune build` to exercise the
native GUI, daemon, binary replay cap, and abrupt process death.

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

This section records the original layout-only version. Process lifetime,
close, save and restore behavior are superseded by [Live session server](#live-session-server).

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
