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
  panes. There is no horizontal scrollbar widget; position is conveyed by
  geometry alone and by the layout indicator. (A minimap or edge indicator
  is explicitly out of scope for v1.)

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
  area pans the viewport live (with the standard macOS rubber-band feel
  approximated by a spring settling onto the nearest column boundary).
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
rounded to the nearest column boundary. Restore reconstructs the same
strip. Floating panes continue to persist as they do today.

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
### Strip direction

The strip has a **direction**: horizontal (columns, the default) or
vertical (rows). In vertical mode the layout mirrors the horizontal
semantics exactly:

- Rows are uniform height and extend beyond the bottom edge.
- Splitting down inside a row creates a new row below it; splitting
  right inside a row stacks horizontally within the row.
- The viewport is a vertical pixel offset; focus-follow, spring
  animation, peek keys (`cmd+alt+up/down` scroll one row), wheel
  interaction (vertical wheel/trackpad pans the strip; horizontal wheel
  pans nothing in vertical mode since scrollback uses the dominant
  axis), row open/close animations, undo-close, and mode switching all
  mirror the horizontal behavior.
- Direction is per tab, session-persisted, and configurable via
  `default_layout_direction` in `~/.mlrex/config.json` (`horizontal` |
  `vertical`); a palette command "Toggle Strip Direction" flips it for
  the focused tab.

- Out of scope (v1): minimap/edge indicators, per-column resize,
  drag-to-reorder with the mouse, rubber-banding beyond strip ends
  (spring snap only).

## Alternatives considered

- **Accordion (aerospace-style)**: unfocused columns collapse to thin
  strips instead of extending offscreen. Rejected for v1: two collapsing
  behaviors (accordion + minimized floating capsules) confuse the model,
  and the strip model preserves content visibility of neighboring columns,
  which is the point of a terminal multiplexer layout.
- **Full niri semantics** (infinite vertical stacks as first-class,
  workspace-wide strip across tabs): rejected — tabs already scope pane
  sets in a terminal; per-tab strips match user expectations.
- **Horizontal scrollbar widget**: rejected for v1; terminals are
  keyboard-first, and the geometry itself communicates position. Revisit
  after user feedback.
