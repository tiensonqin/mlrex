# mlrex

A GPU-native terminal in OCaml, built on [lui](https://github.com/logseq/lui)'s
self-drawn native backend — tabs, split panes, and spring-animated layout.

Design targets and the interaction research behind them: [docs/ux-comparison.md](docs/ux-comparison.md).

For fonts, scrollback, appearance and session restore, see
[Configuring mlrex](docs/config.md). Press ⌘F to search a pane and its history.

## Build

Requires opam with `lui` pinned to a checkout of github.com/logseq/lui:

```sh
opam pin add lui /path/to/lui --kind path
opam reinstall lui
dune build src/main.exe
_build/default/src/main.exe
```
