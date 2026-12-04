# Mouse latency in the native window

## Where the time goes

* **SDL already wakes on mouse input.** The main thread waits for an SDL
  event *or* the earliest deadline. The 250 ms idle ceiling is not a
  mouse-poll interval. The waking event is dispatched immediately;
  polling drains the rest of the queue before the frame decision. mlrex
  does not drop motion or replace button/motion sequences with one final
  event. This does not say how many HID samples the OS passes to SDL.
* **An idle display link was costing a refresh.** After routing, even
  an idle, ready Metal surface would arm the display callback, wait for
  its SDL wake, and only then start drawing. The driver now submits a
  visual pointer change on the same wake if there was no frame start
  in the previous two refresh periods and no tick is outstanding. A busy
  renderer keeps the update pending. Recent frames still use the display
  link; hidden windows still don't paint. Wheel, keyboard and socket
  traffic didn't need a new timer. Recent pointer paints also keep an
  active window's Metal layer from being trimmed to 1×1 just because
  the *text* cursor has gone idle.
* **State and pixels have different deadlines.** Motion updates the
  divider ratio, floating origin, tab order (when crossing another
  center), or selection endpoint during dispatch; no spring trails the
  hand. Terminal mouse reports are sent during dispatch too. Paint
  samples the latest state, flushes, lays out and submits in the same
  admitted frame. A hover/selection/divider repaint used to run the
  ordinary reducer, geometry setup and terminal size sync on each
  packet. These invalidations now share a frame with pending PTY output;
  one cell resize per intermediate pointer pixel isn't necessary. A
  button release supplies the final coordinate even without a separate
  motion event there.
* **Hit testing was not the main measured delay.** Pane/lane searches
  scan geometry, and the old move handler could resolve the same surface
  or pane several times. It now shares each result within the event,
  not across frames. It still accounts for current window geometry and
  the last painted rectangles of moving panels/Find. System cursor
  changes don't wait for a frame: the router selects a cached **SDL**
  cursor instead of setting NSCursor behind SDL's back. The colored
  divider/hover controls, unlike the system cursor, are window pixels.

## Measurement

`test/bench_mouse_latency.py` launches a private server, PTY and real
960×540 Metal window for each interaction. A test-only producer in that
GUI stamps packets with `SDL_GetTicksNS()` and calls `SDL_PushEvent()`
from a separate thread. This exercises the actual wait, dispatch, paint
and async present paths without posting a global click or warping the
system pointer. The split/float/tab setup is finished before sampling;
no script timer drives the measured events.

```sh
eval $(opam env) && dune build
python3 test/bench_mouse_latency.py --compositor
```

To reproduce the comparison without switching the working tree, run the
following from the same checkout with the same opam switch and Ghostty
library. The patch adds **only** timestamp probes to this exact baseline.

```sh
ref=$(mktemp -d "$PWD/_build/mouse-before.XXXXXX")
git archive aa7b8a9 | tar -x -C "$ref"
patch -d "$ref" -p1 < test/mouse_trace_aa7b8a9.patch
cp -R lib "$ref/lib"
cp test/bench_mouse_latency.py test/mouse_feed.c "$ref/test/"
dune build --root "$ref" src/main.exe lib/libghostty-vt.dylib
python3 "$ref/test/bench_mouse_latency.py" --compositor
```

Requires a logged-in Mac, clang and `pkg-config sdl3`. The optional
`--compositor` also needs Swift and Screen Recording permission; the
existing `window_frames.swift` probe captures only the benchmark window,
excludes the system cursor, saves no images and records the display time
of changed images. Pass an existing empty directory to retain the logs.
For a real mouse, run `MLREX_MOUSE_STATS=1 _build/default/src/main.exe`:
event, dispatch start/end, admitted frame start and submission timestamps
are all in SDL monotonic **nanoseconds**. Logging adds overhead.

**Endpoints:** “submit” ends after the repaint/async Metal submission
returns, not when the GPU finishes or the image reaches the display.
“Compositor” ends at the first *changed* image after submission and
before the next isolated input. It does not identify a specific pixel
and excludes intervals without such a sample (counts below). Neither
includes physical mouse, USB/Bluetooth, OS-to-SDL, or panel scanout
latency. The virtual Mac exposes 60 Hz, not a 120 Hz panel.

### Before and after

Baseline `aa7b8a9` with only the timestamp probes, versus the updated
driver. Same VM, fixture, app size and compositor probe. **32 isolated
motion packets per row**, 110–190 ms apart. Values are median / p95
in ms (nearest-rank p95). These are about starting or resuming feedback,
not 32 simulated display ticks or a guarantee for a user's Mac.

| Interaction | SDL event → submit, before | After | Route end → frame start, before | After |
|---|---:|---:|---:|---:|
| Hover into/out of pane header | 19.36 / 27.05 | 8.29 / 16.21 | 11.73 / 16.34 | 0.25 / 0.40 |
| Extend text selection | 16.31 / 27.13 | 5.26 / 9.16 | 11.21 / 20.78 | 0.20 / 0.32 |
| Drag pane divider | 23.19 / 36.19 | 10.98 / 20.62 | 10.76 / 17.40 | 0.24 / 0.31 |
| Move floating pane by its header | 18.15 / 29.00 | 7.24 / 11.95 | 9.27 / 18.85 | 0.22 / 0.41 |
| Drag tab across a reorder threshold | 17.77 / 25.59 | 5.26 / 9.73 | 11.87 / 17.42 | 0.17 / 0.48 |

For example, in the **divider** run the SDL timestamp → start of routing
was 0.84 / 1.30 ms before and 0.67 / 1.15 after. Routing itself was
0.26 / 0.58 → 0.04 / 0.05 ms. Frame start → submit was still
10.11 / 19.25 ms after; removing the idle wait does **not** make rendering
free. Percentiles of individual stages do not add up to a percentile of
the total.

| SDL event → next changed compositor image | Before (matched) | After (matched) |
|---|---:|---:|
| Header hover | 46.81 / 60.06 (32/32) | 39.26 / 50.21 (28/32) |
| Selection | 43.88 / 65.21 (32/32) | 32.40 / 51.83 (32/32) |
| Divider | 55.32 / 67.29 (30/32) | 42.03 / 53.75 (30/32) |
| Floating move | 45.43 / 67.54 (32/32) | 33.43 / 48.56 (30/32) |
| Tab reorder | 47.26 / 65.49 (30/32) | 33.59 / 50.09 (30/32) |

**Continuous motion is different.** A second trajectory drove the
already-grabbed divider for 1.5 s at a measured 240.0 packets/s in both
runs. All **360/360** packets arrived, in order. There were 86 → 91
submissions containing new samples; the compositor saw 83 → 87 distinct
images in the input interval (58.37 → 60.00 changed images/s by adjacent
intervals). Latest applied sample → submit was **7.30 / 11.17 → 6.24 /
10.20 ms**. Earlier positions superseded before a paint aren't counted
as displayed frames. Across *all* packets, queue → dispatch was
0.24 / 5.12 → 0.22 / 5.36 ms: motion can still queue during a paint.
The large improvement was eliminating a needless wait on a quiet window,
not displaying 240 positions per second on a 60 Hz screen.
