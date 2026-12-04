"""Visible Mac GUI; a producer thread pushes timestamped SDL events while the
normal GUI thread is idle or painting. No global clicks or mouse warps.
Pass an existing empty directory to retain logs."""

import argparse
import math
from pathlib import Path
import random
import re
import shlex
import statistics
import subprocess
import tempfile
import time

from test_persist import APP, env, server, state, until


def summary(ns):
    ms = sorted(t / 1e6 for t in ns)
    return f"{statistics.median(ms):.2f}/{ms[math.ceil(len(ms) * .95) - 1]:.2f}"


def run(base, compositor):
    if not base.is_dir() or any(base.iterdir()):
        raise ValueError("expected an existing empty directory")
    lib = base / "feed.dylib"
    sdl = subprocess.check_output(["pkg-config", "--cflags", "--libs", "sdl3"], text=True)
    subprocess.run(["clang", "-Wall", "-Wextra", "-dynamiclib", Path(__file__).with_name("mouse_feed.c"),
                    *shlex.split(sdl), "-o", lib], check=True)
    probe = base / "probe"
    if compositor:
        subprocess.run(["swiftc", "-O", "-parse-as-library", Path(__file__).with_name("window_frames.swift"),
                        "-o", probe], check=True)
    rng = random.Random(42)
    print("p50/p95 in ms: SDL stamp→dispatch | route | end of route→slot | slot→submit | stamp→submit")
    for label, setup in (("hover", []), ("selection", []), ("divider", ["split"]),
                         ("float", ["newfloat"]), ("tab", ["newtab"])):
        home = base / label
        home.mkdir()
        log = home / "app.log"
        capture = None
        samples = home / "compositor.log"
        with server(home), log.open("w") as out, samples.open("w") as output:
            gui = subprocess.Popen([APP, "--width", "960", "--height", "540"], cwd=home,
                                   env=dict(env(home, setup), DYLD_INSERT_LIBRARIES=str(lib),
                                            MLREX_MOUSE_STATS="1"), text=True,
                                   stdin=subprocess.PIPE, stdout=out, stderr=out)
            try:
                until(lambda: log.exists() and "mouse_frame:" in log.read_text(), "GUI did not start")
                def ready():
                    tabs = state(home)["windows"][0]["tabs"]
                    return {"tab": len(tabs) == 2, "float": bool(tabs[0].get("floating")),
                            "divider": "split" in tabs[0]["tree"]}.get(label, True)
                until(ready, "scripted setup did not finish")
                if compositor:
                    capture = subprocess.Popen([probe, str(gui.pid)], stdout=output)
                    until(lambda: capture.poll() is not None or "ready" in samples.read_text(), "no capture")
                    assert capture.poll() is None
                time.sleep(.8)  # let startup geometry/animations settle
                window = int(re.search(r"mouse_window: win=0 id=(\d+)", log.read_text())[1])
                def post(kind, x, y):
                    gui.stdin.write(f"{kind} {window} {x} {y} 0\n")
                    gui.stdin.flush()

                anchor = {"selection": (81, 127), "divider": (479, 191),
                          "float": (64, 83), "tab": (86, 17)}
                if label in anchor:
                    post(0, *anchor[label])
                    post(1, *anchor[label])
                    time.sleep(.18)
                positions = []
                for i in range(32):
                    x, y = {"hover": (107 + i, 53 if i % 2 == 0 else 116),
                            "selection": (102 + 10*i, 127), "divider": (413 + 4*i, 191),
                            "float": (80 + 3*i, 83 + i), "tab": (380 if i % 2 == 0 else 86, 17)
                            }[label]
                    positions.append((x, y))
                    post(0, x, y)
                    time.sleep(.11 + rng.random() * .08)
                stream = []
                if label == "divider":
                    # Feed the whole trajectory at once. The separate SDL
                    # producer spaces it against absolute deadlines, rather
                    # than letting Python sleep jitter set the packet rate.
                    for i in range(360):
                        x, y = (450 + (i % 60 if i % 120 < 60 else 60 - i % 60), 198)
                        stream.append((x, y))
                        gui.stdin.write(f"0 {window} {x} {y} 4166667\n")
                    gui.stdin.flush()
                    until(lambda: log.read_text().count("y=198.0 event=") >= len(stream), "stream stalled")
                    time.sleep(.2)
                if label in anchor:
                    post(2, *(stream or positions)[-1])
                    time.sleep(.2)
            finally:
                if capture:
                    capture.terminate()
                    capture.wait(timeout=5)
                gui.stdin.close()
                gui.terminate()
                gui.wait(timeout=5)
        trace = log.read_text()
        assert "renderer: lui_metal" in trace
        events = [(float(x), float(y), int(e), int(a), int(b), changed == "true")
                  for x, y, e, a, b, changed in re.findall(
                      r"mouse_event: win=0 kind=move x=(\S+) y=(\S+) event=(\d+) start=(\d+) end=(\d+) changed=(\w+)", trace)]
        frames = [(int(a), int(b)) for a, b in re.findall(r"mouse_frame: .* start=(\d+) submitted=(\d+)", trace)]
        if compositor:
            ticks, monotonic = re.search(r"mouse_window: .* ticks=(\d+) monotonic=(\S+)", trace).groups()
            offset = float(monotonic) * 1e9 - int(ticks)
            visible = [float(line) * 1e9 - offset for line in samples.read_text().splitlines()
                       if not line.startswith("ready")]
        def report(name, points, stream=False):
            wanted = set(points)
            ev = [e for e in events if e[:2] in wanted]
            # Exclude the setup move on the first tab.
            if label == "tab":
                ev = ev[-len(points):]
            assert [e[:2] for e in ev] == points, f"missing/out-of-order motion: {name}"
            assert all(e[-1] for e in ev), f"not every {name} move invalidated its frame"
            seen = {}
            for i, (_, _, stamp, start, end, _) in enumerate(ev):
                slot, submitted = next(f for f in frames if f[0] >= end)
                if not stream:
                    assert i == len(ev) - 1 or submitted < ev[i+1][2], "missed isolated move"
                # Intermediate positions superseded before paint are not
                # frames. Measure the age of the last applied sample at submit.
                seen[slot] = stamp, start, end, submitted
            samples = [(a-s, b-a, k-b, p-k, p-s) for k, (s, a, b, p) in seen.items()]
            print(f"{name}: events={len(ev)} frames={len(seen)}", *(summary(v) for v in zip(*samples)), flush=True)
            if stream:
                print(f"  actual packet rate: {(len(ev)-1)*1e9/(ev[-1][2]-ev[0][2]):.1f} Hz")
                print("  all packet queue/route:", summary([e[3]-e[2] for e in ev]), summary([e[4]-e[3] for e in ev]))
                if compositor:
                    during = [t for t in visible if ev[0][2] <= t <= ev[-1][2]]
                    if len(during) > 1:
                        print(f"  {len(during)} changed compositor images; "
                              f"{(len(during)-1)*1e9/(during[-1]-during[0]):.2f} fps")
            elif compositor:
                changes = []
                for i, (stamp, _, _, submitted) in enumerate(seen.values()):
                    next_event = ev[i+1][2] if i+1 < len(ev) else stamp + 110_000_000
                    change = next((t for t in visible if submitted <= t < next_event), None)
                    if change is not None:
                        changes.append(change - stamp)
                print(f"  stamp→next changed compositor image: {len(changes)}/{len(ev)}",
                      summary(changes) if changes else "n/a", flush=True)
        report(label, positions)
        if stream:
            report("divider-stream", stream, stream=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", nargs="?", type=Path)
    parser.add_argument("--compositor", action="store_true")
    args = parser.parse_args()
    if args.directory:
        run(args.directory.resolve(), args.compositor)
    else:
        with tempfile.TemporaryDirectory() as directory:
            run(Path(directory), args.compositor)
