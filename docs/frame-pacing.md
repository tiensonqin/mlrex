# Native window frame pacing

**The Apple VM presents visibly, but exposes only 60 Hz.** CoreGraphics
reported display 1 at 1600×1200, current refresh 60.0 Hz; every mode in
`CGDisplayCopyAllDisplayModes` had the same rate. AppKit returned
`Apple Virtual`, `maximumFramesPerSecond = 60`. SDL selected 60 Hz with a
working display link. `system_profiler SPDisplaysDataType` gave no display
listing; hardware info identified `VirtualMac2,1`, Apple M4 Pro (Virtual).
**120 Hz scanout has not been verified.** Use a real 120 Hz display for that
test; changing the headless clock is not a substitute.

## What was actually displayed?

LUI increments its Metal counter only for a drawable presented handler with
`presentedTime > 0`. A standalone CAMetalLayer probe got `presentedTime=0.0`
on the Apple Paravirtual device. Meanwhile, ScreenCaptureKit observed hundreds
of distinct mlrex window images while the original GUI logged zero displayed
frames throughout. The zero meant **no usable Metal feedback**, not a blank
or stuck window. The GUI now reports missing feedback as `unavailable` and
reports submission rate separately. Neither submission nor command-buffer
completion counts as a displayed image.

The table measures distinct window images **at the compositor**, not physical
panel scanout. Same VM, 960×540 Metal window, real SDL event loop, private
PTY, baseline `0675b0a` vs the refresh-paced driver. The scrolling pane
receives a numbered line about every 2 ms; the spring is a visible split
divider retargeted with real keyboard events before it settles. Each sample
window is approximately five seconds, excluding startup.

| Changed window images | Frames | FPS | p50 / p95 interval (ms) | Variance (ms²) | Min / max (ms) | Short / late intervals |
|---|---:|---:|---:|---:|---:|---:|
| Scroll, before | 296 | 59.20 | 16.67 / 16.67 | 3.72 | 16.67 / 33.33 | 0 / 4 |
| Scroll, after | 299 | 59.80 | 16.67 / 16.67 | 0.93 | 16.67 / 33.33 | 0 / 1 |
| Split spring, before | 122 | 23.65 | 50.00 / 66.67 | 215.98 | 16.67 / 66.67 | 0 / 107 |
| Split spring, after | 301 | 58.82 | 16.67 / 16.67 | 5.44 | 16.67 / 33.33 | 0 / 6 |

FPS = 1000 / mean adjacent interval in ms. Variance is the population variance
of the intervals. Short = below 0.75 refresh periods; late = above 1.5. The
final trace shows no visible doublets, but **not every refresh contained a
changed image**. No-op paints and frames never sampled by the compositor are
not counted. Another run measured 59.60 / 59.61 visible fps (scroll / spring)
with two late intervals in each. In the tabulated run app-side timestamps
were noisier: 59.78 fps scroll / 59.41 fps spring, with variances of
4.22 / 13.14 ms². This difference is why the app-side rate alone cannot
establish smoothness.

There were four idle submissions in 2.26 s with the blinking cursor. For
16 isolated `x` keystrokes, post → submission after the PTY echo was 23.62 ms
median / 34.25 ms p95. Post → next changed compositor sample after that
submission was 57.42 / 70.37 ms. The latter detects a window change, not
the identity of a particular glyph. At 16 samples p95 is the maximum.

## Why the scheduler changed

* Scrolling was already close to 60 Hz. Each socket wake could nevertheless
  invalidate **all** windows and flush the reactive tree before deciding
  whether a frame was due. The new driver reads sockets promptly but publishes
  accumulated PTY changes for their owning window once per admitted frame.
* Previously, springs stepped on event-loop wakes with capped Euler steps.
  While moving, the loop shortened its 250 ms housekeeping timeout to 16 ms,
  **in addition to** render/present work and display-link waiting. Now springs
  use actual monotonic frame time and the analytic damped trajectory. Continuing
  motion rearms the display callback without waiting for another key or timer.
* Metal keeps layer sync on, uses the window's display link, and enqueues the
  present asynchronously. If the renderer is busy at a slot, pending work
  stays dirty. Quiet windows need no display callback to wake for the next
  socket or input event. Timer-paced fallbacks count the period from frame
  start, not render completion. The reported display rate is rechecked on
  monitor changes and capped at 120 Hz; if the mode has no fixed rate, the
  driver asks the Cocoa window's own screen for its maximum.

## Reproduce

```sh
eval $(opam env) && dune build
python3 test/bench_frame_pacing.py                  # logged-in Mac
python3 test/test_frame_clock.py                    # deterministic motion only
```

Grant screen capture and keyboard posting permissions for the native
benchmark. Keep the test window visible and focused. The Swift probe subscribes only to
the new client's window, excludes the cursor, skips unchanged pixels, and
uses each complete frame's `SCStreamFrameInfo.displayTime`. It saves no
images. Pass an existing empty directory to retain `app.log` and
`compositor.log`; stdout lists the measured time ranges. For a 120 Hz run
verify `frame_clock: … target_hz=120.00` **and** check changed compositor
intervals around 8.33 ms. The synthetic test samples the same spring on 60
and 120 Hz clocks (29 / 58 steps to settle here); it checks equal positions
and velocities at equal times, not render throughput.

### Wheel input is not a frame clock

Layout pans update the logical offset on receipt of each packet; only the
paint waits for a display slot. While the finger drives the viewport there
is no viewport spring to step. The 200 ms release deadline shares the SDL
wait with other UI deadlines; a stationary offset does not request a
continuous stream of paints during that interval.

To check units on this VM, a private Cocoa SDL 3.4.20 window received an
AppKit `NSEvent` created with `CGEventCreateScrollWheelEvent` in pixel
units. `hasPreciseScrollingDeltas` was true. `scrollingDeltaX/Y = (-3, 1)`
became SDL `wheel.x/y = (0.3, 0.1)`; `(-95, 8)` became `(9.5, 0.8)`.
The app-side regressions (`test/test_scrolling.py`, `test/test_colscroll.py`)
push floating-point wheel events through the real SDL queue and inspect
the viewport before and after release. These are unit and routing checks,
not physical trackpad latency measurements. On hardware, `MLREX_RAWLOG=1`
logs the incoming SDL wheel units.
