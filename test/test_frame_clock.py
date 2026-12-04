"""Synthetic spring trajectory regression, NOT a display FPS benchmark."""
from pathlib import Path
import re
import subprocess
import tempfile

from test_persist import APP, env, server


def trajectory(hz):
    with tempfile.TemporaryDirectory() as tmp, server(Path(tmp)):
        p = subprocess.run([APP, "--headless", str(12 + hz), "--width", "440", "--height", "240"],
                           cwd=tmp, env=dict(env(Path(tmp), ["split"]), MLREX_DEBUG_ANIM="1",
                                             MLREX_HEADLESS_HZ=str(hz), MLREX_SLOWMO="1"),
                           capture_output=True, text=True, timeout=30, check=True)
    steps = re.findall(r"anim cur=([-.\d]+) target=0\.50 vel=([-.\d]+) dt=([\d.]+)", p.stderr)
    assert steps and all(abs(float(dt) - 1 / hz) < .00006 for _, _, dt in steps)
    return [(float(x), float(v)) for x, v, _ in steps]


def opening_split():
    with tempfile.TemporaryDirectory() as tmp, server(Path(tmp)):
        actions = ["splitdown", "inspect", "inspect", *(["idle"] * 42), "inspect"]
        p = subprocess.run([APP, "--headless", "155", "--width", "640", "--height", "340"],
                           cwd=tmp, env=dict(env(Path(tmp), actions), MLREX_SCRIPT_STEP="3"),
                           capture_output=True, text=True, timeout=30, check=True)
    viewports = re.findall(r"^rect pane-2-grid \S+ (\S+) \S+ (\S+)$", p.stdout, re.M)
    assert len(viewports) == 3, viewports
    first, middle, settled = [tuple(map(float, viewport)) for viewport in viewports]
    assert first[0] > middle[0] > settled[0], viewports
    assert first[1] < middle[1] < settled[1], viewports
    rows = re.findall(r"^screen total=\d+ top=\d+ rows=(\d+)", p.stdout, re.M)
    assert len(rows) == 3 and rows[0] == rows[1] == rows[2], rows


if __name__ == "__main__":
    a, b = trajectory(60), trajectory(120)
    # Debug samples precede integration: index zero is the initial split.
    assert len(a) > 16 and len(b) > 32 and abs(len(a) * 2 - len(b)) <= 1
    assert a[:16] == b[:32:2] and b[1] != b[0]
    assert a[0] == (1., 0.) and b[1][0] < 1., (a[:2], b[:2])
    print(f"OK: 60/120 Hz synthetic spring: {len(a)}/{len(b)} steps; same path at equal times")
    opening_split()
    print("OK: the new viewport grows from the edge at its final PTY row count")
