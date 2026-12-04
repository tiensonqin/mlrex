"""Visible-window pacing benchmark for a logged-in Mac (screen capture and
keyboard posting permissions required). No headless clock, synthetic event
loop or other users' windows/processes. Pass an empty directory to retain logs.
"""

import ctypes as C
import itertools
import math
import re
import statistics
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

from test_persist import APP, env, server, until


FIXTURE = r"""
import os, time
from pathlib import Path
home = Path(os.environ['HOME'])
i = 0
while True:
    if (home / 'scroll').exists():
        os.write(1, f'{i:08d}   the quick brown fox jumps over the lazy dog   {i:08d}\n'.encode())
        i += 1
        time.sleep(.002)
    else:
        time.sleep(.025)
"""


def post(pid, code, modifiers):
    cg = C.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    cf = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cg.CGEventCreateKeyboardEvent.argtypes = [C.c_void_p, C.c_uint16, C.c_bool]
    cg.CGEventCreateKeyboardEvent.restype = C.c_void_p
    cg.CGEventSetFlags.argtypes = [C.c_void_p, C.c_uint64]
    cg.CGEventPostToPid.argtypes = [C.c_int, C.c_void_p]
    cf.CFRelease.argtypes = [C.c_void_p]
    flags = 0
    def send(k, down):
        event = cg.CGEventCreateKeyboardEvent(None, k, down)
        cg.CGEventSetFlags(event, flags)
        cg.CGEventPostToPid(pid, event)
        cf.CFRelease(event)
    for k, flag in modifiers:
        flags |= flag
        send(k, True)
    send(code, True)
    send(code, False)
    for k, flag in reversed(modifiers):
        flags &= ~flag
        send(k, False)


def report(label, samples, start, end, hz):
    ts = [t for t in samples if start <= t <= end]
    assert len(ts) > 2, f"No changing frames during {label}"
    dt = sorted((b - a) * 1000 for a, b in itertools.pairwise(ts))
    short = sum(t < .75 * 1000 / hz for t in dt) if hz else 'n/a'
    late = sum(t > 1.5 * 1000 / hz for t in dt) if hz else 'n/a'
    print(f"{label}: n={len(ts)} fps={1000/statistics.mean(dt):.2f} "
          f"p50={statistics.median(dt):.2f}ms p95={dt[math.ceil(.95*len(dt))-1]:.2f}ms "
          f"sd={statistics.pstdev(dt):.2f}ms variance={statistics.pvariance(dt):.2f}ms² "
          f"min/max={min(dt):.2f}/{max(dt):.2f}ms short/late={short}/{late}")


def run(home):
    if not home.is_dir() or any(home.iterdir()):
        raise ValueError(f"expected an empty benchmark directory: {home}")
    probe = home / 'probe'
    subprocess.run(['swiftc', '-O', '-parse-as-library', Path(__file__).with_name('window_frames.swift'),
                    '-o', probe], check=True)
    shell = home / 'fixture'
    shell.write_text('#!' + sys.executable + '\n' + FIXTURE)
    shell.chmod(0o700)
    log, samples = home / 'app.log', home / 'compositor.log'
    ranges = []
    with ExitStack() as stack:
        stack.enter_context(server(home))
        def start(cmd, **kwargs):
            p = subprocess.Popen(cmd, cwd=home, **kwargs)
            stack.callback(p.wait)
            stack.callback(p.kill)
            return p
        gui = start([APP, '--width', '960', '--height', '540'],
                    env=dict(env(home), SHELL=str(shell), LUI_FRAME_STATS="1"),
                    stderr=subprocess.STDOUT, stdout=stack.enter_context(log.open('w')))
        until(lambda: 'renderer: lui_metal' in log.read_text(), 'no Metal renderer')
        time.sleep(.6)
        capture = start([probe, str(gui.pid)], stdout=stack.enter_context(samples.open('w')))
        until(lambda: capture.poll() is not None or 'ready' in samples.read_text(), 'capture timeout')
        assert capture.poll() is None, 'compositor capture failed'
        idle_start = time.monotonic()
        time.sleep(2.25)
        idle_end = time.monotonic()
        (home / 'scroll').touch()
        time.sleep(.8)
        t = time.monotonic()
        time.sleep(5)
        ranges.append(("scroll", t, time.monotonic()))
        (home / 'scroll').unlink()
        time.sleep(.4)
        post(gui.pid, 2, [(55, 1 << 20)])  # Cmd-D: split
        time.sleep(.8)
        # Retarget the divider before it settles to measure a continuous spring
        # without counting stationary time between short animations.
        t = time.monotonic()
        for i in range(40):
            post(gui.pid, 124 if i % 10 < 5 else 123, [(59, 1 << 18), (58, 1 << 19)])
            time.sleep(.13)
        ranges.append(("spring", t + .3, time.monotonic()))
        time.sleep(.8)
        keys = []
        for _ in range(16):
            keys.append(time.monotonic())
            post(gui.pid, 7, [])  # x: real SDL input, then real PTY line-discipline echo
            time.sleep(.25)
        keys_end = time.monotonic()
    app = log.read_text()
    lines = samples.read_text().splitlines()
    mode_hz = float(next(line.split()[1] for line in lines if line.startswith('ready ')))
    # Some variable-refresh modes have no fixed CG rate. In that case the
    # driver uses the window's NSScreen; measure tails against that target.
    targets = re.findall(r'frame_clock: win=0 target_hz=(\S+)', app)
    hz = float(targets[-1]) if targets else mode_hz
    print(f"refresh: CG mode={mode_hz:g} Hz, pacing target={hz:g} Hz")
    visible = [float(s) for s in lines if not s.startswith('ready ')]
    submissions = list(map(float, re.findall(r'frame_stats: frame=\d+ time_s=(\S+)', app)))
    assert '"split":' in (home / 'state/session.json').read_text(), 'Cmd-D did not split'
    for label, t, end in ranges:
        print(f"{label}: {t:.6f}..{end:.6f}")
        report(label + ' submitted', submissions, t, end, hz)
        report(label + ' compositor', visible, t, end, hz)
    idle = sum(idle_start < t < idle_end for t in submissions)
    print(f"idle: {idle} submissions in {idle_end-idle_start:.2f}s (blinking cursor)")
    pumps = list(map(float, re.findall(r'pump_stats: time_s=(\S+) activity=1\b', app)))
    latency, visible_latency = [], []
    for i, (t, end) in enumerate(zip(keys, [*keys[1:], keys_end])):
        pump = next((p for p in pumps if t <= p < end), None)
        assert pump is not None, f"no PTY echo for key {i + 1}; keep the test window focused"
        submission = next((v for v in submissions if pump <= v < end), None)
        assert submission is not None, f"no submitted frame after echo {i + 1}"
        latency.append(1000 * (submission - t))
        # This endpoint observes a changed window, not a specific glyph.
        visible_change = next((v for v in visible if submission <= v < end), None)
        assert visible_change is not None, f"no changed compositor frame after echo {i + 1}"
        visible_latency.append(1000 * (visible_change - t))
    print(f"echo: {len(keys)} keys, post → frame submission p50={statistics.median(latency):.2f}ms "
          f"p95={sorted(latency)[math.ceil(.95*len(latency))-1]:.2f}ms")
    print(f"echo: post → next changed compositor frame after submission "
          f"p50={statistics.median(visible_latency):.2f}ms "
          f"p95={sorted(visible_latency)[math.ceil(.95*len(visible_latency))-1]:.2f}ms")
    print(*[line for line in app.splitlines() if line.startswith('display_stats:')][-3:], sep='\n')


if __name__ == '__main__':
    if len(sys.argv) > 1:
        run(Path(sys.argv[1]).resolve())
    else:
        with tempfile.TemporaryDirectory() as home:
            run(Path(home))
