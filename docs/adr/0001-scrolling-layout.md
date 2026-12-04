# ADR 0001: Scrolling pane layout

Status: proposed
Date: 2026-12-04

## Context

mlrex panes today live in a binary split tree ("dwindle"-style): every pane is
always visible, and opening more panes shrinks all of them. Past four or five
panes the cells become too small to be useful, so the practical ceiling of a
tab is low. Tiling window managers have converged on a second model that
avoids this ceiling entirely: the **scrolling layout** pioneered by niri and
popularized by Hyprland's scrolling mode and PaperWM — windows line up in a
strip extending beyond the screen edge, the screen is merely a viewport, and
focus movement scrolls the viewport with it.

Key observations from the tiling ecosystem:

- niri/PaperWM arrange windows in an infinite horizontal strip of columns;
  a column may stack several windows vertically. The viewport follows the
  focused column with smooth animation. Trackpad horizontal scrolling is a
  first-class interaction.
- Hyprland scrolling mode keeps the strip horizontal with per-workspace
  layout choice; the layout choice itself (dwindle / scrolling / floating)
  cycles per workspace and is remembered.
- No major terminal emulator offers a scrolling pane layout today. Existing
  terminals are all binary-split or tab-only. This is a differentiator.

mlrex already has the primitives this design needs: spring-animated geometry
(the same motion channels used for split open/close), a window-level mouse
router with deterministic geometry, floating panes in an overlay layer, and
per-tab layout state. The scrolling layout is a new *layout mode* of a tab,
not a new kind of pane: shells, scrollback, selection, and session
persistence are all unchanged.

## Decision

### Layout modes per tab

A tab is in exactly one of three layout modes, cycling with a single command
(`Toggle Layout`, bound to `⌃⇧L` and in the palette, plus a layout indicator
in the tab strip that cycles on click):

1. **Tiled** (the current binary split tree; default, unchanged behavior).
2. **Scrolling** — described below.
3. The existing floating panes are orthogonal: they overlay whichever tiled
   mode the tab is in, unchanged.

The mode is per-tab, persists in the session file, and restoring a tab
restores its mode. Switching modes never kills shells: the pane set is
preserved and re-laid-out.

### The scrolling model

In scrolling mode a tab's panes form **columns** ordered left to right:

- Each column is exactly one pane wide and as tall as the content area.
  Column width is uniform and configurable (`scroll_column_width` in
  config, default `0` = auto: max(80 columns of text + chrome, one third of
  the window width), so one to three columns are typically on screen).
- A column may optionally hold a vertical **stack** of panes: splitting down
  inside a column divides that column vertically instead of creating a new
  column; splitting right creates a new column to the right of the focused
  one. This preserves all four directional split gestures in a way users can
  predict.
- Panes can be reordered: moving a pane left/right swaps columns;
  moving a pane up/down reorders within its stack. Same modifier keys as the
  tiled mode's move commands.
- The strip extends beyond the right edge of the window without shrinking
  panes. Its position is shown by a thin, non-interactive indicator at
  the bottom when the strip overflows.

### Viewport and navigation

The **viewport** is the visible window into the strip, defined by a
horizontal pixel offset:

- Focusing a column scrolls the viewport so the column is fully visible
  (nearest-edge minimal scroll, niri-style — never scrolls farther than
  needed). The scroll is a spring animation on the same motion channel as
  split transitions.
- Directional focus navigation (`⌘⌃←/→/↑/↓`) moves across columns and within
  stacks geometrically, exactly as users expect from the tiled mode.
- `⌘⌥←/→` scrolls the viewport by one column without changing focus
  ("peek"); `⌘⌥↑/↓` is reserved for future stack expansion.
- Direct manipulation: horizontal wheel/trackpad scrolling over the content
  area pans the viewport live. A spring settles to an adjacent boundary
  with a bias toward the last movement: crossing one fifth of the gap to
  the next stop is enough, including when the trailing stop is closer
  than a full column. The tiled column uses the same rule for its rows.
  Shift-wheel is NOT required — horizontal scroll events from trackpads pan
  directly; a vertical wheel over the strip still scrolls the hovered
  pane's terminal scrollback. Mouse-users without horizontal scrolling can
  drag the content background edge areas — explicitly out of scope for v1.
- "Scroll a specific column" is just focus: clicking anywhere in a column
  focuses it and the viewport follows. The rightmost visible column can be
  focused-and-centered with a dedicated command `Focus Rightmost Column`
  (palette) — and symmetrically `Focus Leftmost Column`.

### Geometry and animation

- Opening a new column animates: the new column springs in from the right
  edge of its insertion point while existing columns slide — the same
  spring vocabulary as split-open today, extended to horizontal translation.
- Closing a column springs its width to zero while later columns slide
  left; closing the last pane of a column in a stack collapses the column.
- Detaching a pane keeps surviving content at the viewport's leading edge
  where possible. Cards spring from their previous window positions into
  the shortened strip; the floating panel is independent of that spring.
- Undo-close reopens the column at its original strip position.
- The viewport offset is part of the animated state: mode switches
  (tiled ↔ scrolling) cross-fade/reposition rather than jumping, using one
  spring pass. Mode switching never blocks input.

### Mouse routing

The window-level mouse router gains a strip-coordinate transform: in
scrolling mode, content-area x coordinates are translated by the current
viewport offset before hit-testing panes. All existing hit logic (pane
focus, selection, divider lanes, header buttons) is unchanged in strip
coordinates. Columns have no draggable dividers in v1 — column width is
uniform; per-column manual resize is out of scope.

### Persistence

session.json gains per-tab: `layout_mode`, and for scrolling mode the pane
order (column order, stack order within columns) plus the viewport offset
rounded to a column origin. During a wheel gesture this is the biased
snap destination; otherwise the nearest stop is used. Restore clamps the
origin to the reachable strip. Floating panes persist as they do today.

### Configuration

`~/.mlrex/config.json`:

- `scroll_column_width`: pixels, `0` = auto (default)
- `default_layout`: `"tiled"` (default) | `"scrolling"` — applies to new tabs

## Consequences

- A tab becomes useful with far more panes open: narrow columns stay
  readable at any count because they never shrink.
- Horizontal-strip navigation is the main new muscle memory; the keyboard
  contracts above keep it consistent with existing directional navigation.
- The binary split tree remains the model within a column's vertical stack
  only; the implementation can reuse most of the split-tree rendering with
  a strip wrapper, rather than inventing a second layout engine.
### Column vertical scrolling (tiled mode)

Independent of the strip layout, individual **columns in tiled mode** may
enter vertical scrolling. The motivating scenario is replacing the Logseq
right sidebar: a sidebar-like column whose panes stay full-height instead
of being compressed, scrollable as a vertical strip of panes.

- In tiled mode a column (the rightmost column by default) can be
  toggled into **column-scroll** state with a palette command ("Toggle
  Column Scroll") or `ctrl+shift+S` while focus is in that column.
- In column-scroll state, panes in the column no longer divide the
  column height: each keeps a uniform full height (config
  `scroll_row_height`, 0 = auto: full content height), arranged in a
  vertical strip that may extend beyond the column's bottom edge.
- The column has its own vertical viewport offset. Vertical wheel /
  trackpad over the column scrolls the pane strip (the same
  focus-follow + spring-snap rules as the horizontal strip apply:
  nearest-edge minimal scroll when focus changes within the column,
  spring-animated). Terminal scrollback scrolling inside a pane keeps
  working with `shift+wheel` or when the column viewport is already at
  rest on that pane and the pane has scrollback — read the existing
  strip-vs-scrollback disambiguation and mirror it vertically.
- Focus navigation `ctrl+cmd+up/down` moves within the column strip
  with the viewport following; moving focus out of the column leaves
  the viewport where it is.
- Column-scroll state is per column, per tab, session-persisted.

- Out of scope (v1): minimaps, per-column resize,
  drag-to-reorder with the mouse, rubber-banding beyond strip ends
  (spring snap only), multiple simultaneous column-scroll columns in
  one tab.

Implementation clarifications:

- The tiled tree has no column objects. A column is the maximal subtree
  of purely up/down splits containing the focused leaf (a single leaf also
  qualifies). A left/right fork interrupts a stack; independently aligned
  tiles in different subtrees are not merged. This keeps surrounding tiles
  and saved divider ratios unchanged. In a nested stack the viewport fits
  its subtree; the auto **row** height is still the full content height.
- V1 always acts on tiled focus, not a right-edge hit test. Toggling another
  column transfers scrolling to it. Floats and zoom do not expose a column
  viewport; switching to the horizontal strip suspends the tiled presentation.
- The horizontal strip separates wheel ownership by axis. Both operations
  here use Y, so a settled, fully presented grid with history gets ordinary
  terminal wheel routing; its header still pans the strip. Shift-wheel on
  a grid always takes the terminal path. Vertical session offsets preserve
  settled nearest-edge positions rather than rounding those positions away
  (only an unfinished wheel gesture is rounded to its snap destination).

## Alternatives considered

- **Accordion (aerospace-style)**: unfocused columns collapse to thin
  strips instead of extending offscreen. Rejected for v1: two collapsing
  behaviors (accordion + minimized floating capsules) confuse the model,
  and the strip model preserves content visibility of neighboring columns,
  which is the point of a terminal multiplexer layout.
- **Full niri semantics** (infinite vertical stacks as first-class,
  workspace-wide strip across tabs): rejected — tabs already scope pane
  sets in a terminal; per-tab strips match user expectations.
- **Draggable scrollbar widget**: the strip and column have passive edge
  indicators in response to user feedback. The underlying panes retain
  pointer input; keyboard navigation does not require a scrollbar.
