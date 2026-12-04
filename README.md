# mlrex

A GPU-native terminal in OCaml, built on [lui](https://github.com/logseq/lui)'s
self-drawn native backend — tabs, split panes, and draggable floating terminals.
Press ⌥⌘Return to float or dock a pane, and ⌥⌘M to minimize a floating pane.
Click its capsule to restore it. See [Floating panes](docs/api-migrations.md#floating-panes).

Press ⌃⇧L or click **Tiled / Strip** to switch the current tab to a
[scrolling column layout](docs/api-migrations.md#scrolling-pane-layout).
Split right for another column, split down to stack, or use ⌥⌘←/→ to peek
without moving keyboard focus.

Quit or close a window without stopping its shells. On relaunch, mlrex
reattaches to the same processes and replays their terminal output. Use
**Kill Session Server** in the command palette to end all sessions.

Design targets and the interaction research behind them: [docs/ux-comparison.md](docs/ux-comparison.md).

For fonts, scrollback, appearance and session restore, see
[Configuring mlrex](docs/config.md). Press ⌘F to search a pane and its history.

## Build

Requires opam with `lui` pinned to a checkout containing the
[Metal window rendering update](https://github.com/logseq/lui/commit/9481a71ed9e20bd3d61ca4b139237606260280bd).
To build against that revision, run:

```sh
git -C /path/to/lui switch --detach 9481a71ed9e20bd3d61ca4b139237606260280bd
opam pin add lui /path/to/lui --kind path
opam reinstall lui
dune build src/main.exe
_build/default/src/main.exe
```

To measure the normal one-window GUI separately from its session daemon,
see [macOS startup memory](docs/startup-memory.md).
