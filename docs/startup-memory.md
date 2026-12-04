# One-window startup memory on macOS

The budget is **40,000,000 bytes for the GUI process**, not the sum of the
GUI, shell and session daemon. We measure the ordinary 960×640 Metal window,
including the prompt, chrome and blinking cursor. This is an idle benchmark,
not a cap on a busy terminal with history, more panes or a larger display.

## Reproduce

From the repo, in a graphical login with the normal shell and no OCaml runtime
overrides:

```sh
eval "$(opam env)" && dune build
python3 test/bench_startup_memory.py --runs 3 --ages 5 60 150 --out /tmp/mlrex-footprint
```

The harness creates a fresh `MLREX_HOME` for each run, starts a private
`--server`, waits for its socket, then launches `_build/default/src/main.exe`
with no flags. Time is measured from the GUI's `renderer=lui_metal` window
log. It samples `/usr/bin/footprint -f bytes -p PID` for each PID separately,
reports the auxiliary **`phys_footprint`** value (not RSS, peak, or the tool's
dirty subtotal), and exits nonzero if any client sample exceeds the budget.
`--out` also keeps `vmmap -summary` reports. `--exe` can point to a saved
pre-change binary with its matching dylib. Do not type into the window or run
the benchmark headless.

## Measurements

arm64 macOS 26.6.2 (25G83), OCaml 5.5.0, default Dune profile, zsh prompt,
one pane, drawable scale 1.00. All MB in these tables are decimal.

**The final GUI passed all nine samples.** The largest was 37,915,008 bytes,
2,084,992 bytes below budget. Before the changes, all six samples at 60
or 150 seconds exceeded 40 MB, despite passing at 5 seconds.

| Idle age | GUI before: median (min–max), MB | GUI after: median (min–max), MB |
|---|---:|---:|
| 5 s | 37.46 (37.37–37.52) | **35.49** (35.46–35.57) |
| 60 s | 40.29 (40.18–41.11) | **37.41** (36.00–37.87) |
| 150 s | 40.86 (40.34–41.21) | **37.59** (35.95–37.92) |

The separate daemon was 8.50–8.54 MB before and 8.49–8.54 MB after across
these same samples. In a separate untouched final process the GUI measured
36.05, 36.26 and **36.33 MB** at 300, 450 and 600 seconds; the daemon was
9.23 MB at those times. Its footprint is not included in the GUI numbers.

The reconstructed pre-persistence/find/theme revision (`ab71f4f`) measured
37.31 MB at 5 s and 39.37 MB at 150 s. It used the **current** LUI and a
compatibility adjustment for the shadow property; it is not the historic
shipping binary. The roughly 36 MB earlier report is plausible, but the
like-for-like startup difference does **not** show a 10 MiB client regression.

### What is charged to each process?

First run from each build, 5 s, dirty categories from `footprint`. “Other”
includes smaller categories and the adjustment from dirty total to physical
footprint. The GC and malloc zone numbers below are different views of these
same pages; do not add them again.

| Category (MB) | GUI before | GUI after | Daemon before | Daemon after |
|---|---:|---:|---:|---:|
| `MALLOC_SMALL` | 13.418 | 13.550 | 1.835 | 1.868 |
| `MALLOC_TINY` + malloc metadata | 1.098 | 1.098 | 0.410 | 0.410 |
| Untagged `VM_ALLOCATE` | 7.520 | 6.881 | 3.424 | 3.424 |
| IOSurface | 5.046 | 5.046 | 0 | 0 |
| IOAccelerator (graphics) | 2.703 | 1.475 | 0 | 0 |
| `__DATA` + `__DATA_DIRTY` | 4.330 | 4.330 | 2.102 | 2.102 |
| Other / adjustment | 3.258 | 3.192 | 0.734 | 0.734 |
| **`phys_footprint`** | **37.374** | **35.572** | **8.505** | **8.537** |

* `vmmap -w` found **two** 960×640 BGRA `CAMetalLayer Display Drawable`
  surfaces of 2,400 KiB each; they account for most of the IOSurface row.
  Neither display resolution nor buffering was reduced. In the pre-change
  mapping, the executable's `__TEXT` was 4,992 KiB virtual, 3,504 KiB
  resident and zero dirty; its `__DATA` was 1,488 KiB dirty. Ghostty's
  `__TEXT` was 1,440 KiB virtual, 608 KiB resident, zero dirty; its `__DATA`
  was 16 KiB dirty.
* `vmmap -summary` showed the GUI default malloc zone at 12.9 → 13.0 MiB
  dirty and about 10.6 → 9.4 MiB allocated; QuartzCore at 640 → 656 KiB
  dirty with about 93 KiB allocated. Releasing live objects does not
  immediately return all charged allocator pages to macOS.
* In separate diagnostic binaries, `Gc.quick_stat` before a forced major
  collection and `Gc.stat` after it separated heap capacity from live data.
  At ~6 s the GUI major heap was 894,245 → 678,026 words before collection,
  803,845 → 568,325 words after it, of which 473,369 → 313,974 words were
  live (**3.79 → 2.51 MB**). The daemon had 218,722 live words (1.75 MB)
  in both builds. One word is 8 bytes; the minor heap was 262,144 words
  (2 MiB) in both. At 150 s, GUI live data was 532,603 → 320,880 words
  (4.26 → 2.57 MB). These probes were **not** used for budget measurements.

## What changed and what didn't

* **Glyph atlases:** The host initially gives every window a 512² mask and a
  512² four-byte color atlas. mlrex now reseeds the pristine atlases at 128²
  before first paint: 80 KiB instead of 1,280 KiB of initial pixels. The
  original CPU arrays become collectible before GPU upload. The existing
  allocator doubles the atlases on demand and keeps lasting glyphs at the
  same pixel coordinates. The GUI's graphics charge fell by 1,228,800 bytes.
  A real-window before/after pixel comparison of styled text, combining marks,
  CJK and emoji found no differences in the tested glyph area; the mask grew
  to 512² and the color atlas to 256² for that fixture.
* **Viewport extraction:** `mlterm_row` reuses one immutable plain-space cell
  within each row. Styled spaces, wide tails and nonblank graphemes retain
  their individual values and column positions. A 120×40 sparse viewport
  allocated 422,816 → 42,256 OCaml bytes per read; `test/test_term.ml` checks
  both allocation and styled-space fidelity.
* **Idle blinking:** Memprof traced surviving allocations to LUI's bounded
  8,192-op **UI patch journal** and to text strings from cursor-row redraws.
  For a plain prompt with the cursor in trailing padding, alternating phases
  recorded 24 and 6 operations, creating two text nodes every full blink.
  Leaving that blank cursor cell in its own text run takes two color-property
  changes per phase and creates no nodes. Selected, highlighted or nonblank
  text keeps its existing shaping path. The text style cache now drops
  obsolete node IDs when the store revision changes; they could not produce
  a cache hit even before this change.
* **Persistence:** The 10 MiB replay ring belongs to `Session_server`. It
  starts at 4 KiB per shell and grows with output; attach snapshots copy
  only the bytes present. The client decodes one wire frame at a time into
  its Ghostty terminal; it does not maintain a second replay ring. An
  isolated `proc_pid_rusage` probe creating and resizing empty Ghostty
  terminals measured a 49,152-byte footprint increase for one terminal and
  917,696 bytes total for 32; these are marginal working-set measurements,
  not a reservation per pane.
* **Find/theme/GC:** Search handles and the highlight matrix are conditional
  on find; the indexed-color palette is lazy. No find, theme, scrollback,
  GC policy, frame scheduler or input changes were needed for these savings.
  The persistence tests still replayed exactly the newest 10,485,760 bytes
  and preserved live output across client restart.
