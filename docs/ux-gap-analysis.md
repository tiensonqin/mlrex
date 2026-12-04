# mlrex gap analysis: Rex vs gorex vs mlrex

Compiled Dec 2026 from the live audit (`/tmp/rex-gorex-audit.md`, evidence
screenshots `/tmp/rex-gorex-audit-shots/`), gorex source
(`/Users/devin/repos/gorex`), and mlrex code. Every item verified or
explicitly marked unverified.

This is the original audit. For the implemented Wave 2/3 behaviors, including
current shortcuts, geometry and regression checks, see [API migrations](api-migrations.md).
The floating-pane gap in this historical audit is now implemented; see
[Floating panes](api-migrations.md#floating-panes) for the v1 scope.
The persistent-process gap is also implemented: see
[Live session server](api-migrations.md#live-session-server) for lifecycle and replay limits.

Legend: **[lui]** = framework-layer capability to build into lui ·
**[app]** = mlrex application-layer work · **[bug]** = defect, not a feature gap

## 1. Pane model

| Capability | Rex | gorex | mlrex | gap |
|---|---|---|---|---|
| Split directions | 4 + Best Fit ⌘⏎ | 2 (right/down) | 4 | mlrex ahead of gorex; Best Fit missing **[app]** |
| Floating panes | YES — deep surface: New Floating Pane, Float/Dock ⌥⌘↩, minimize, minimize-all ⌃⌥⌘↩, corner placement, per-pane overlay header with split/zoom/dock/minimize/close | no | no | **[lui]** overlay/floating layer + **[app]** |
| Zoom pane | ⇧⌘↩, context menu, header button | ⇧⌘↩, header double-click | implementing now | done in-flight |
| Split animation | 250–300ms glide, ease-out | instant layout, 160ms card transition | spring ~280ms | mlrex matches Rex |
| Pane headers | yes: icon + `zsh ~`, hover buttons (split/zoom/float/minimize/close); Always/Hover/Hidden setting; Comfortable/Compact styles | yes: 33px, glyph 14.5px, name 12.5/600 + detail 12.5/500 α.86, hover+focus buttons split/zoom/close, dbl-click zoom | **none** | **[app]** major — no per-pane header at all |
| Pane status states | activity/unread/mute per tab | idle/running/quiet/attention, orange attention dot 7px, green busy dot 5.5px | activity dot only on tabs | **[app]** pane-level status + attention |
| Divider hit width | unverified | full 8px gap, 3×36/36×3 pill on hover, resize cursor | 11px invisible lane | **[app]** hover pill visual + resize cursor |
| Divider double-click reset | unverified | yes → 0.5 | no | **[app]** small |
| Keyboard divider move | ⌃⌥⌘+arrows (move pane) | ⌃⌘+arrows 5% steps | implementing now (⌃⌥+arrows) | note: mlrex uses ⌃⌥ since ⌃⌘ is focus-nav |
| Ratio clamp | unverified | drag 0.08–0.92, kbd 0.1–0.9 | 0.1–0.9 | ok |
| Equalize | autobalance (optional, animated) | ⌃⌘= | palette only | **[app]** keybinding |
| Right-click context menu | Copy/Paste/Split×4/Float/Zoom/Close/Reset/AutoFill | Copy/Paste/Select All/Clear Scrollback | **none** | **[app]** major |
| Reset/restart terminal | Reset Terminal (context menu) | Restart Shell in Pane | no (dead pane silently corpse) | **[app]** + bug B7 |

## 2. Tabs

| Capability | Rex | gorex | mlrex | gap |
|---|---|---|---|---|
| Width behavior | shrink-to-fit, compresses (10 tabs all visible) | content-measured 120–214, shrink min 64, fadeText not ellipsis | fixed 148px | **[bug B1]** overflow at 6+ tabs + **[app]** content-width |
| Program tiles in tabs | stacked 3–4 deep | stacked max 2, 5px peek, rim light + sheen | none | **[app]** signature visual missing |
| Label composition | name + detail | name 13.5/500 + detail 13.5/400 fainter | single-color label | **[app]** |
| Double-click rename | unverified | yes, inline | palette rename only | **[app]** |
| Context menu | unverified | Rename/Reset Name/Move L/R/New/Close/Close Others | none | **[app]** |
| Drag reorder visual | unverified | dragged opacity 0.4, drop-target 1.5px accent border, siblings slide 160ms | instant swap, no drag visual | **[lui]** FLIP position transition + **[app]** drag ghost |
| Hover close button | yes (hover reveal) | yes hover-only | yes hover-only | parity |
| ⌘1–9 direct tab select | via macOS standard? | yes ⌘1…⌘9 | no | **[app]** small |
| Show tab count overflow | compressed pills | shrink-to-fit | — | same as B1 |
| Move tab to new window | yes | no | no | **[app]** later |
| Mute/unread | yes ⌥⇧U | attention auto | no | **[app]** later |

## 3. Terminal text & input

| Capability | Rex | gorex | mlrex | gap |
|---|---|---|---|---|
| Font | Menlo 12pt configurable, line-height setting, weight, contrast opts | JetBrains Mono embedded 11.6pt, 8–32 clamp | Menlo 13 hardcoded | implementing ⌘± now |
| Cursor | block, style configurable | block, blink 600ms | block blink (rate untuned) | **[app]** cursor style config later |
| Selection color | theme-aware | rgba blue .20/.28 alpha | #3d5288 solid | **[app]** alpha-blend selection |
| Rectangle selection | unverified | Option/Alt-drag | no | **[app]** |
| Select all | ⌘A | yes (screen+scrollback) | no | **[app]** small |
| Type-clears-selection | unverified | yes + scrolls to bottom | no | **[bug B5]** |
| Scroll-back snap on output | unverified | no snap on output, snap on type/paste | never snaps | **[app]** snap on type |
| Wheel speed | unverified | 3 rows/notch, precise fractional | raw dy rows | **[bug B6]** scale |
| Keyboard scroll | unverified | Shift+PgUp/PgDn one page | no | **[app]** |
| Visible scrollbar | policy exists, visually minimal | none drawn | none | parity-ish, low pri |
| Scrollback size | unverified | 10MB default | ghostty default | ok |
| Find in terminal | YES ⌘F floating bar, ⌘G/⇧⌘G next/prev | no | no | **[app]** major (Rex parity) |
| OSC8 hyperlinks | yes machinery | yes + row-text URL scan, ⌘-click opens | no (FFI in flight) | **[app]** wire after FFI lands |
| OSC52 clipboard | unverified | yes | no | **[app]** small |
| Bracketed paste | yes (ghostty) | yes, mode 2004 | no (FFI in flight) | wire after FFI |
| Mouse reporting | yes (ghostty) | yes | no (FFI in flight) | wire after FFI |
| IME / wide chars | yes | yes | no — CJK breaks grid | **[bug B3]** major |
| Option-as-meta | unverified | plugin supports, off by default | no | **[app]** later |

## 4. Sessions, windows, system

| Capability | Rex | gorex | mlrex | gap |
|---|---|---|---|---|
| Sessions | first-class ⌘K change/rename/close, remote hosts | persistent server — shells survive window close, ⌥⌘Q ends all | none | **[app]** major architectural decision |
| Restoration | relaunch restores layout | full layout+session restore | none | **[app]** |
| Settings window | full SwiftUI: Server/General/Remote/Interface/Themes/Terminal/Shortcuts/Integrations/Notifications/Developer | none (appearance+fontSize only) | none | **[app]** later |
| Appearance | themes + auto/light/dark + tint | light/dark/system full dual schemes | dark only | **[lui]** theme tokens + **[app]** light scheme |
| Notifications | OSC9/777 + completion + attention model | OSC9/777 + 8s-idle completion notify + attention | none | **[app]** |
| Keybinding customization | palette footer ⌘↩ real UI | no | no | **[app]** later |
| Min window size | unverified | 560×340, default 1000×620 | unconstrained | **[app]** trivial |
| Last tab close | unverified | closes window | spawns fresh tab | **[app]** decide semantics |
| Fullscreen | ⌃⌘F native | ⌃⌘F | untested | verify |
| Multi-window | yes, move tab to window | yes | no | **[app]** later |

## 5. mlrex bug list (defects, prioritized)

- **B3 wide chars** — CJK/emoji render as 1-cell width, grid corrupts. Must use wcwidth per cell in rendering + cursor math. HIGH
- **B1 tab overflow** — fixed 148px pills, 6+ tabs exceed window. Need compression/overflow. HIGH
- **B5 type doesn't clear selection** — typing should collapse selection + snap to bottom. MED
- **B6 wheel scroll raw** — dy pixels treated as rows; needs notch scaling (3 rows) + precise fractional accumulation. MED
- **B7 dead pane corpse** — shell exit leaves pane with no visual state/affordance; should show exited + restart option. MED
- **B2 selection viewport-relative** — selecting scrolled-back content uses viewport coords; dragging in scrollback selects wrong region (verify). MED
- **B8 undo-close loses scrollback** — respawns fresh shell; acceptable design tradeoff, document. LOW
- **B9 cursor 0,0 artifact** — white block at top-left in fresh pane before first draw (seen in screenshots; verify reproducibility). LOW
- **B10 scrollback selection of output region** — sel_text extraction untested across scroll boundary. LOW
- **B11 selection doesn't auto-scroll** — dragging to top/bottom edge should scroll viewport. MED (every real terminal does this)
- **B12 no visual feedback on dead clicks** — clicks outside any pane/pill/lane silently do nothing (minor polish). LOW

## 6. Prioritized implementation order (recommendation)

Wave 1 (in flight via subagents): mouse reporting FFI, bracketed paste FFI,
hyperlink FFI, text size ⌘±⌘0, zoom pane, keyboard divider, clear screen.

Wave 2 (terminal correctness): B3 wide chars, B5, B6, B2, B11, mouse/URL/bracketed-paste wiring, select-all ⌘A, type-snap-bottom.

Wave 3 (pane UX): pane headers with hover buttons + status dots, context menus, divider hover pill + dbl-click reset, tab overflow fix B1, content-driven tab width, ⌘1-9.

Wave 4 (framework): [lui] floating/overlay layer (Rex floating panes), FLIP position transitions for tab reorder, light theme tokens; [app] find-in-terminal.

Wave 5 (architecture): sessions/persistence decision, restoration, notifications, settings.
