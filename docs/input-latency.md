# Native terminal input latency

Run `eval $(opam env) && dune build`, then `python3 test/bench_input_latency.py`
on a logged-in Mac with permission to post keyboard events. The script uses a
private `MLREX_HOME`, server and PTY, targets only its own 960×540 Metal
window, and runs real `/usr/bin/vim`. Times below are from one arm64 Mac and
are not performance guarantees or a comparison with Rex.

| Key post → completed frame, median / p95 (ms) | Baseline `9c3a527` | New GUI, v1 daemon | New GUI and daemon |
| --- | ---: | ---: | ---: |
| Echo (16 keys) | 58 / 282 | 18 / 43 | 22 / 61 |
| Vim open (5) | 289 / 303 | 58 / 64 | 58 / 63 |
| Vim exit after ~2.8 s (5) | 310 / 340 | 34 / 44 | 28 / 36 |
| Vim exit after ~0.53 s (5) | 324 / 326 | 137 / 143 | 22 / 28 |

These historical measurements end at the first synchronous Metal present
return after the last output pump, **not physical scanout**. At five samples
p95 is the maximum. The baseline was built with only the same pump timestamp
added. The current GUI submits asynchronously: running this script now times
frame **submission**, so do not directly compare its render endpoint to that
table. For independent compositor measurements see [frame pacing](frame-pacing.md).

* **Missing socket wake.** A separate detailed baseline trace measured
  0.19 ms median from text dispatch to socket write and 0.08 ms from write
  to daemon receipt. Echo was waiting on the GUI side: final PTY byte to
  GUI read was 254 ms median. Timing depends on whether output beats the
  pump before SDL sleeps, which is why median echo varies with the workload.
  With the retained benchmark's delayed echo (75 ms intentional delay),
  median fixture write → pump fell from 174 to 1.5 ms; no key or timer
  change was needed to wake SDL.
* **Vim’s quick-exit wait.** The old daemon control above isolates the GUI
  fix from terminal replies. In the PTY trace Vim waited ~100 ms before it
  emitted the final alternate-screen exit bytes when a terminal query
  remained pending. The new GUI answers cursor position, device attributes
  and mode queries only on designated live bytes; see [wire compatibility](api-migrations.md).
* **Rendering and history.** An editor open generated ~2.2 kB; exit was
  120 bytes including the fixture's 5-byte completion marker. Median total
  Ghostty parse time on open was under 0.1 ms in the detailed trace.
  Across all frames in the table's baseline/final runs, median measured
  allocation fell from 1,160,848 to 596,152 bytes and median minor
  collections from one to zero (84 vs 96 frames; not the same frame mix).
  Ordinary rendering extracts only the viewport. A separate 120×28
  viewport-extraction probe measured 0.065 ms median both at one retained
  row and at 31,973 retained rows; active Find can search history.
