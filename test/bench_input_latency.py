"""Native GUI benchmark. Run on a logged-in Mac with permission to post keys.

Unlike --headless or MLREX_SCRIPT, this leaves the real SDL wait undisturbed.
All CGEvents target the new client PID, and the server owns only private PTYs.
"""

import ctypes as C
import math
import random
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from test_persist import APP, env, server, until


FIXTURE = r"""
import os, subprocess, termios, time, tty
from pathlib import Path

saved = termios.tcgetattr(0)
tty.setraw(0)
Path("ready").touch()
while True:
    key = os.read(0, 1)
    if not key:
        break
    if key == b'v':
        termios.tcsetattr(0, termios.TCSANOW, saved)
        subprocess.run(['/usr/bin/vim', '-Nu', 'NONE', '-i', 'NONE', '-n',
                        '-c', 'nnoremap q :q!<CR>', 'file.txt'], check=True)
        tty.setraw(0)
        os.write(1, b'DONE ')
        with open('exits', 'a') as f: f.write('q')
    else:
        if key == b'a': time.sleep(.075)  # output after the UI has gone idle
        with open('echoes', 'a') as f: f.write(f'{time.monotonic():.9f}\n')
        os.write(1, key)
"""


def key_sender(pid):
    cg = C.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cg.CGEventCreateKeyboardEvent.argtypes = [C.c_void_p, C.c_uint16, C.c_bool]
    cg.CGEventCreateKeyboardEvent.restype = C.c_void_p
    cg.CGEventPostToPid.argtypes = [C.c_int, C.c_void_p]
    cg.CGEventSetFlags.argtypes = [C.c_void_p, C.c_uint64]
    cf.CFRelease.argtypes = [C.c_void_p]

    def post(key, *, command=False):
        for down in (True, False):
            e = cg.CGEventCreateKeyboardEvent(None, {"x": 7, "a": 0, "v": 9, "q": 12}[key], down)
            if command:
                cg.CGEventSetFlags(e, 1 << 20)  # kCGEventFlagMaskCommand
            cg.CGEventPostToPid(pid, e)
            cf.CFRelease(e)
    return post


def report(name, times):
    ms = sorted(t * 1000 for t in times)
    print(f"{name}: n={len(ms)} median={statistics.median(ms):.2f} ms "
          f"p95={ms[math.ceil(.95 * len(ms)) - 1]:.2f} ms")


def bench(home):
    (home / "file.txt").write_text("".join(
        f"VIMBENCH {i:03d} — This line fills the screen on editor startup.\n" for i in range(100)))
    shell = home / "fixture"
    shell.write_text("#!" + sys.executable + "\n" + FIXTURE)
    shell.chmod(0o700)
    log = home / "client.log"
    cfg = dict(env(home), SHELL=str(shell), LUI_GPU="metal", LUI_FRAME_STATS="1")
    cfg.pop("MLREX_WRITE", None)
    actions = []
    with server(home), log.open("w") as out:
        gui = subprocess.Popen([APP, "--width", "960", "--height", "540"],
                               env=cfg, cwd=home, stdout=out, stderr=out)
        try:
            until(lambda: (home / "ready").exists() and "frame_stats:" in log.read_text(),
                  "GUI did not start")
            post = key_sender(gui.pid)
            rng = random.Random(42)
            time.sleep(.75)
            for stroke in "x" * 16 + "a" * 8 + "vq" * 5 + "VQ" * 5:
                key = stroke.lower()
                actions.append((stroke, time.monotonic()))
                post(key)
                # Capital labels mark exits while Vim's query deadline is still active.
                time.sleep((2.8 if stroke == "v" else .53) + rng.random() * .12)
            assert (home / "exits").read_text() == "q" * 10, "Vim did not run/exit on each command"
            post("q", command=True)
            assert gui.wait(timeout=5) == 0, "GUI did not shut down cleanly"
        finally:
            if gui.poll() is None:
                gui.kill()
            gui.wait()

    # On macOS Python monotonic and SDL's performance counter use mach absolute
    # time. Select the first application frame submission *after the last output
    # pump*, not a blink frame or a frame showing only the start of Vim output.
    text = log.read_text()
    assert "renderer: lui_metal" in text
    pumps = [(float(t), int(n)) for t, n in
             re.findall(r"pump_stats: time_s=(\S+) activity=(\d+)", text)]
    frames = [float(t) for t in re.findall(r"frame_stats: frame=\d+ time_s=(\S+)", text)]
    echoes = iter(map(float, (home / "echoes").read_text().splitlines()))
    latency = {k: [] for k in "xavqVQ"}
    wake = {k: [] for k in "xa"}
    for i, (k, start) in enumerate(actions):
        end = actions[i+1][1] if i+1 < len(actions) else float("inf")
        updates = [(t, n) for t, n in pumps if start < t < end]
        assert updates, f"no output for key {k}; check permission to post keyboard events"
        last = updates[-1][0]
        latency[k].append(next(t for t in frames if last <= t < end) - start)
        if k in wake:
            assert sum(n for _, n in updates) == 1, "unexpected background output"
            wake[k].append(last - next(echoes))
    for k, label in [("x", "Keystroke echo"), ("a", "Delayed echo"), ("v", "Vim open"),
                     ("q", "Vim exit"), ("Q", "Quick Vim exit")]:
        report(label + ": key post → frame submission", latency[k])
        if k in wake:
            report("  fixture write → GUI pump", wake[k])


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        bench(Path(directory))
