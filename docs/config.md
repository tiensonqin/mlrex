# Configuring mlrex

Create `~/.mlrex/config.json` to change the defaults for newly launched
windows and panes, including restored ones. Restart mlrex after editing the
file. All keys are optional; without a file, mlrex uses the defaults below.

```json
{
  "font_family": "Menlo",
  "font_size": 15,
  "scrollback_lines": 10000,
  "default_layout": "scrolling",
  "scroll_column_width": 0,
  "scroll_row_height": 0,
  "theme": "light"
}
```

| Key | Default | Meaning |
| --- | --- | --- |
| `font_family` | `"Menlo"` | An installed terminal font family. Use a monospaced font so glyphs fit the cell grid. Menlo is the fallback. |
| `font_size` | `13` | Integer terminal font size in logical pixels, clamped to 8–32. The window's font-size shortcuts still work; they do not rewrite this setting. |
| `scrollback_lines` | Unset (Ghostty's native budget) | Nonnegative integer target for **physical rows per pane**, including wrapped rows. Ghostty prunes complete pages, not individual rows: more history than the target, even at zero, can remain. Ghostty's byte budget also applies. |
| `default_layout` | `"tiled"` | `"tiled"` or `"scrolling"` for new tabs, including a new window's first tab. Restored tabs use their saved mode; a legacy session without a mode is tiled. |
| `scroll_column_width` | `0` | Uniform strip column width in logical pixels. `0` (auto) uses the greater of 80 text cells plus pane insets and one third of the current window width. A positive integer selects a fixed width (up to 16384, the session geometry limit). Invalid or negative values use auto. |
| `scroll_row_height` | `0` | Height in logical pixels of each pane in a **scrolling tiled column**, including its header and insets. Auto (`0`, missing, negative, or invalid) is the full window content height below the tab strip. Positive integers select a fixed height, capped at 16384. Does not affect normal tiles or the horizontal strip. |
| `theme` | `"dark"` | `"light"` or `"dark"` for window chrome and default terminal foreground/background. Explicit terminal palette/RGB colors are not inverted. |
| `resume_policy` | `"off"` | `"verify-mac-only"` opts in to executing [authenticated OSC 7577 program reports](osc7577.md) without confirmation on **cold** pane restoration. Unrecognized values disable it. Read at **session server startup**, not on GUI reattachment. |

**Toggle Light/Dark Theme** in the command palette changes the running theme
and saves just `theme`, preserving the other JSON fields. Unknown settings
are ignored. An unreadable file produces a diagnostic on stderr; mlrex
continues with defaults.

Click **Tiled / Strip** beside the tab strip's **+**, or press **Ctrl-Shift-L**,
to change just the current tab. For example, with a 720-point window and
`"scroll_column_width": 300`, opening a third column keeps all three at 300
points; focusing it pans the viewport 180 points, not a whole column.
See [Scrolling pane layout](api-migrations.md#scrolling-pane-layout) for shortcuts
and session compatibility.

For a sidebar, stay in **Tiled**, split right, then split the right-hand pane
down as many times as needed. With focus in the sidebar, press **Ctrl-Shift-S**
(**Toggle Column Scroll**). Each pane now has the configured row height;
the main pane stays put. Wheel over the sidebar or use **Ctrl-Cmd-Up/Down**
to visit its panes. **Shift-wheel** scrolls terminal history; a fully visible,
settled terminal with history also accepts a plain wheel over its grid.
Wheel over the pane header to pan past it. Toggle again to restore the split
ratios. Only one column per tab can scroll at a time.

## Session and file locations

Normal launches restore `~/.mlrex/session.json` if it exists. Shells live
in a separate, automatically started session server, not in the window.
Quitting, closing a window, or losing the GUI process leaves its jobs
running. Relaunch reattaches and replays up to 10 MiB of terminal output
per pane. Closing a **pane or tab** still terminates its shells.

Layout changes are checkpointed automatically. **Save Session** also marks
a layout to return to with **Restore Session** during this run. Restore
reattaches matching shells; it terminates panes discarded by that explicit
restore. The JSON contains geometry, session IDs, tab titles and available
local directories, **not terminal output**. Use **Kill Session Server** to
end all shells and discard all replay history. To start from scratch, do
that, quit, then move `session.json` aside. With program resume enabled,
also remove the private `resume/` directory to discard recorded commands.

To enable program resume, add `"resume_policy": "verify-mac-only"` to
your own non-group/world-writable `config.json`. Plan a server restart
when you can end the current jobs: quitting just the GUI does not apply
this setting. To disable it, set `"resume_policy": "off"` and restart the
server. Disabled startup discards old records in its private `resume/`.
Live-shell reattachment and layout persistence do not require program resume.

Set `MLREX_HOME` to isolate the JSON files **and** server socket. Use a
directory you own that is not writable by others (it is the directory
itself, not a parent of `.mlrex`). For example:

```sh
MLREX_HOME="$(mktemp -d)" _build/default/src/main.exe --headless 120
```

Headless runs normally skip both files so tests cannot overwrite your
desktop session. Supplying `MLREX_HOME` or explicitly passing `--restore`
enables file access in headless mode. See [API migrations](api-migrations.md)
for the session format and automation examples.
