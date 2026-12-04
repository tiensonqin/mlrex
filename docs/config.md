# Configuring mlrex

Create `~/.mlrex/config.json` to change the defaults for newly launched
windows and panes, including restored ones. Restart mlrex after editing the
file. All keys are optional; without a file, mlrex uses the defaults below.

```json
{
  "font_family": "Menlo",
  "font_size": 15,
  "scrollback_lines": 10000,
  "theme": "light"
}
```

| Key | Default | Meaning |
| --- | --- | --- |
| `font_family` | `"Menlo"` | An installed terminal font family. Use a monospaced font so glyphs fit the cell grid. Menlo is the fallback. |
| `font_size` | `13` | Integer terminal font size in logical pixels, clamped to 8–32. The window's font-size shortcuts still work; they do not rewrite this setting. |
| `scrollback_lines` | Unset (Ghostty's native budget) | Nonnegative integer target for **physical rows per pane**, including wrapped rows. Ghostty prunes complete pages, not individual rows: more history than the target, even at zero, can remain. Ghostty's byte budget also applies. |
| `theme` | `"dark"` | `"light"` or `"dark"` for window chrome and default terminal foreground/background. Explicit terminal palette/RGB colors are not inverted. |

**Toggle Light/Dark Theme** in the command palette changes the running theme
and saves just `theme`, preserving the other JSON fields. Unknown settings
are ignored. An unreadable file produces a diagnostic on stderr; mlrex
continues with defaults.

## Session and file locations

Normal launches restore `~/.mlrex/session.json` if it exists. **Save Session**
takes a snapshot of all windows. **Restore Session** replaces the current
windows and their shells with the saved layout and fresh shells. Save any
work in running programs before restoring. On quit, mlrex saves the current
layout automatically. The file includes tab titles, geometry and available
local directories, **not terminal output or running jobs**. To start without
a saved layout, quit mlrex, then move `session.json` aside.

Set `MLREX_HOME` to a directory to read and write both JSON files somewhere
else (it is the directory itself, not a parent of `.mlrex`). For example:

```sh
MLREX_HOME="$(mktemp -d)" _build/default/src/main.exe --headless 120
```

Headless runs normally skip both files so tests cannot overwrite your
desktop session. Supplying `MLREX_HOME` or explicitly passing `--restore`
enables file access in headless mode. See [API migrations](api-migrations.md)
for the session format and automation examples.
