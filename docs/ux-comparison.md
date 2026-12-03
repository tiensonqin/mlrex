# UX comparison: Rex vs gorex

Measured hands-on on macOS (Dec 2026), with screen recordings analyzed
frame-by-frame for animation timing. This document is the design target
specification for mlrex: replicate the best of both, then exceed them.

## 1. Visual design

| Aspect | Rex | gorex |
| --- | --- | --- |
| Window background | Vibrant multi-color gradient (purple/orange), visible only at window edges | Soft pink/lavender 4-stop vertical gradient + right tint, visible around all cards |
| Panes | Flat, full-bleed white rectangles, no corners, no shadow | Rounded cards (r=12) floating over the gradient, layered shadows `(0,1,2,0)` + `(0,6,22,-2)`, 1px border |
| Focused pane | Thin emphasis, subtle | Card background alpha 0.66→0.95, border brightens, shadow deepens — 160 ms color transition |
| Pane header | Minimal: program glyph + `name ~dir` inline at the pane's top-left, transparent background; action buttons appear top-right on hover | Dedicated header row (33 px) inside the card: glyph 14.5 px, name 12.5 px/600, detail 12.5 px/500 alpha 0.86; action buttons fade opacity 0→1 when focused or hovered |
| Tab strip | Pill tabs directly in the title bar, no enclosing track | Pill track (semi-transparent, r=(tabH+4)/2, 0.5 px border) in the title bar; gaps and track edges drag the window |
| Tab item | Stacked program tiles + label; close on hover; active tab lighter | Same idea, measured: tabH 28, width 120–214 shrink-to-fit, active tab white with two soft shadows, hover bg 120 ms fade; inactive separators hidden adjacent to active |
| Program tiles | Stacked up to 3–4 deep | Stacked max 2 behind front, each peeking 5 px, inset 0.8 px/level, rim light border, top sheen gradient, tiny shadow |
| Terminal font | System default mono | JetBrains Mono embedded (4 weights), 11.6 pt |

## 2. Layout behavior

| Behavior | Rex | gorex |
| --- | --- | --- |
| Split directions | 4 (up/left/down/right) + Best Fit ⌘⏎ | 2 (right/down) |
| Split tree | Auto-balanced: new splits redistribute all panes evenly ("Autobalance", can be disabled) | Binary tree with per-node ratio; new split takes half of the focused pane |
| Divider drag | Live resize; manual drag overrides autobalance for that split | Live resize, ratio clamped 0.08–0.92; hover shows a 3×36 pill handle in the gap |
| Divider double-click | (not verified) | Resets ratio to 0.5 |
| Pane zoom | Yes | Yes, plus double-click on pane header toggles |
| Undo close | Yes — ⇧⌘T reopens closed pane/tab | No |

## 3. Motion (measured)

| Animation | Rex | gorex |
| --- | --- | --- |
| Split open/close | **Animated ~250–300 ms**: separators glide, panes resize smoothly, fast start with ease-out decay (measured frame diff peak at +70–130 ms, settle ~+300 ms) | **Instant**: single-frame snap, no layout animation |
| Autobalance redistribution | Animated together with the split (same glide) | n/a |
| Hover/press color changes | Fast fade (unmeasured, feels ~100–150 ms) | 120 ms on buttons, 160 ms on cards/tabs (`ElementTransition{Colors}`) |
| Tab drag reorder | Live: dragged tab follows cursor with elevated/dark style, siblings slide aside to make room | Live: dragged tab opacity 0.4, drop target gets 1.5 px accent border; position transition 160 ms |
| Command palette | Opens centered, fuzzy filters as you type | ⇧⌘P palette, similar |
| Header buttons | Appear on hover | Opacity 0→1 (no layout shift) |
| Activity indicator | Not verified | Static halo dot — deliberately not animated (frame cost) |

## 4. Command surface

Rex palette commands (⌘⇧P, grouped, keybinding footer ⌘⏎):
Split Pane Up/Left/Down/Right/Best Fit, Disable Autobalance Splits, Undo Close,
Always/OnHover/Hide Pane Headers, Change Session ⌘K, Rename Session/Tab,
Add Remote Host…, New Session ⌘N, New Tab ⌘T, Go to Directory… ⇧⌘G,
New Window ⇧⌘N, Show Previous/Next Tab, Move Tab Left/Right ⌃⇧←/→,
Move Tab to New Window, Mute Tab, Mark as Unread ⌥⌘U.

gorex: similar core set minus sessions/remote hosts/undo-close/autobalance.

## 5. Where each wins

**Rex wins:**
- Split layout animation — the single most refined touch; panes never snap
- Autobalance (optional) — splits always even without manual correction
- 4-directional splits + best fit
- Undo close ⇧⌘T
- Sessions, remote hosts, per-session rename — workspace model beyond one window
- Keybinding customization from the palette footer

**gorex wins:**
- Visual richness: cards + shadows + gradient make pane focus legible at a glance; Rex's flat white is harder to parse when many panes are open
- Focused-pane color transition (160 ms) — Rex focus change is abrupt
- Drag-reorder visuals (drop-target accent border)
- fadeText edge-fade for tab labels instead of ellipsis
- Embedded font, text-size adjustment ⌘+⌘−⌘0
- Persistent sessions via background server (panes survive window close)

## 6. mlrex targets — better than both

1. Card-over-gradient aesthetic (gorex) **with** animated layout (Rex):
   splits, closes, zoom, rebalance all glide; nothing snaps.
2. Springs, not just ease-out: slight overshoot on split open (~250 ms,
   spring response 0.28/damping 0.8) — feels alive without delay.
3. 4-directional splits + best-fit + optional autobalance.
4. Undo close with animation reversing the close.
5. FLIP-animated tab reorder: siblings slide with spring, not linear.
6. Activity/attention states with subtle pulse (cheap: 0.5 Hz opacity,
   not continuous redraw).
7. Everything measurable: frame-time budget for animations documented
   and enforced in tests.
