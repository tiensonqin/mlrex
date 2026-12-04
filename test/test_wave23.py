"""Headless input/geometry regressions. Run after dune build on macOS."""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "_build/default/src/main.exe"
FIXTURE = """
import os, tty
tty.setraw(0)
os.write(1, b'\\x1b]2;T\\x07')
while True:
    data = os.read(0, 4096)
    if not data: break
    with open(os.environ['INPUT_LOG'], 'ab') as f: f.write(data)
    if data == b'Q': break
    if data == b'M': os.write(1, b'\\x1b[?1002h\\x1b[?1006h')
    if data == b'B': os.write(1, b'\\x1b[?2004h')
    if data == b'H': os.write(1, b'\\x1b[H\\x1b]8;;https://example.org\\x07link\\x1b]8;;\\x07')
    if data == b'L':
        os.write(1, b'\\x1b[2J\\x1b[3J\\x1b[H' +
                 b'\\r\\n'.join(b'line%02d' % i for i in range(35)))
"""


def run(actions, shell, path, width=640):
    path.write_bytes(b"")
    actions = ["wait", "wait", *actions]
    env = dict(os.environ, SHELL=str(shell), LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8",
               INPUT_LOG=str(path), MLREX_SCRIPT=",".join(actions))
    p = subprocess.run([APP, "--headless", str(20 * len(actions) + 10), "--width", str(width),
                        "--height", "340"], env=env, cwd=ROOT, capture_output=True, text=True,
                       check=True, timeout=45)
    assert "headless done" in p.stdout
    return p.stdout, path.read_bytes()


def panels(output):
    return [s.split("win=0 frame=", 1)[0] for s in output.split("inspect active=")[1:]]


def test_palette(shell, log):
    out, _ = run(["palette", "inspect", "move:300:180", "wheel:-75", "inspect",
                  "type:New Tab", "inspect", "press:200:145", "up:200:145", "inspect"], shell, log)
    opened, scrolled, filtered, chosen = panels(out)

    def vertical_span(snapshot, tag):
        _, y, _, h = map(float, re.search(rf"^rect palette-{tag} (.*)$", snapshot, re.M)[1].split())
        return y, y + h

    first, end = vertical_span(opened, "newtab")
    assert 28 <= end - first <= 32 and end < vertical_span(opened, "closetab")[0]
    top, bottom = vertical_span(opened, "results")
    assert top == first and bottom <= 340 and vertical_span(opened, "killserver")[0] > bottom
    last, end = vertical_span(scrolled, "killserver")
    assert top <= last < end <= bottom and vertical_span(scrolled, "results") == (top, bottom)
    assert vertical_span(filtered, "newtab") == vertical_span(filtered, "results")
    assert "tabs=2" in chosen and "rect palette-results" not in chosen, chosen


def test(shell, log):
    out, _ = run(["type:L", "wait", "inspect", "move:30:100", "wheel:0.25", "wheel:0.25",
                  "inspect", "wheel:1", "inspect", "press:16:73", "move:60:153",
                  "up:60:153", "inspect", "type:x", "inspect", "cmd:a", "inspect",
                  "press:16:121", "move:63:28", "inspect", "wait", "inspect", "up:63:28",
                  "inspect", "wait", "inspect"], shell, log)
    p = panels(out)
    tops = [int(re.search(r" top=(\d+)", block)[1]) for block in p]
    assert tops[:4] == [19, 18, 15, 15], tops
    assert 'selection="line15\\nline16\\nline17\\nline18\\nline19\\nline20"' in p[3], p[3]
    assert tops[4] == 19 and 'selection=""' in p[4], p[4]
    assert 'selection="line00\\n' in p[5] and 'line34"' in p[5], p[5]
    assert tops[6] > tops[7] >= tops[8] == tops[9] and 'selection=""' not in p[7], tops

    out, data = run(["type:M", "wait", "press:25:90", "move:35:90", "up:35:90",
                     "wheel:1", "right:25:90", "right-up:25:90", "inspect", "shift-press:25:90",
                     "move:35:90", "up:35:90"], shell, log)
    assert b"\x1b[<0;2;2M\x1b[<32;3;2M\x1b[<0;3;2m" in data, data
    assert data.count(b"\x1b[<64;3;2M") == 3 and data.endswith(b"\x1b[<2;2;2M\x1b[<2;2;2m"), data
    assert "menu=false" in panels(out)[0], out

    # An up packet may carry a newer coordinate than the last motion.
    # Finish a local drag there, but never manufacture motion for a PTY.
    out, data = run(["type:L", "wait", "press:16:73", "up:60:73", "inspect",
                     "type:M", "wait", "press:25:90", "up:35:90"], shell, log)
    assert 'selection="line19"' in panels(out)[0], out
    assert data.endswith(b"\x1b[<0;2;2M\x1b[<0;3;2m"), data

    # Headless copy/paste uses an isolated clipboard; exercise the actual
    # Cmd-V and context-menu action paths without reading the user's clipboard.
    out, data = run(["type:L", "wait", "press:16:73", "move:60:73", "up:60:73",
                     "cmd:c", "cmd:v", "type:B", "wait", "cmd:v", "right:25:100",
                     "press:56:139", "inspect"], shell, log)
    assert data == b"Lline19B" + b"\x1b[200~line19\x1b[201~" * 2, data
    assert 'selection=""' in panels(out)[0], out
    out, _ = run(["type:H", "wait", "cmd-move:25:74", "inspect", "cmd-press:25:74",
                  "move:25:74", "inspect", "move:95:13", "inspect"], shell, log)
    p = panels(out)
    assert 'link request "https://example.org"' in out, out
    assert len(p) == 3 and all(f"cursor={cursor}" in block for block, cursor in
                               zip(p, ["hand", "ibeam", "arrow"])), p
    out, _ = run(["move:130:17", "inspect", "move:150:17", "inspect",
                  "split", "wait", "press:319:180", "up:426:180", "inspect"], shell, log)
    close, plus, released = panels(out)
    assert "cursor=hand" in close and "cursor=hand" in plus
    assert "rect pane-2-grid 442.0 70.0" in released, released

    out, _ = run(["rename", "type:a title wider than two hundred pixels", "enter",
                  "newtab", "newtab", "press:310:17", "move:80:17", "up:80:17", "inspect",
                  "cmd:2", "inspect", "press:354:17", "inspect", "right:100:17", "inspect",
                  "press:115:82", "type:renamed", "enter", "inspect"], shell, log)
    p = panels(out)
    assert p[0].startswith("0 focus=2 tabs=3") and "rect tab-2 142.0 4.0 214.0 26.0" in p[0], p[0]
    assert p[1].startswith("1 focus=1 tabs=3") and "tabs=2" in p[2], p[1:3]
    assert "menu=true" in p[3] and p[4].startswith("0 focus=2 tabs=2 menu=false"), p[3:]
    out, _ = run(["rename", "type:a title wider than two hundred pixels", "enter",
                  *(["newtab"] * 6), "inspect", *(["newtab"] * 5), "inspect", "cmd:1",
                  "inspect"], shell, log)
    p = panels(out)
    widths = [float(w) for w in re.findall(r"rect tab-\d+ [\d.]+ 4.0 ([\d.]+)", p[0])]
    assert len(widths) == 7 and 64 < widths[0] < 214 and min(widths) >= 64, widths
    assert "rect tab-12 " in p[1] and "rect tab-1 " in p[2], p

    out, _ = run(["move:550:60", "press:550:60", "wait", "move:319:180", "inspect", "press:319:180",
                  "move:426:180", "up:426:180", "inspect", "double:425:180", "wait",
                  "wait", "inspect", "move:273:60", "press:273:60", "inspect",
                  "right:140:120", "inspect", "escape", "inspect",
                  "right:140:120", "press:15:200", "inspect"], shell, log)
    p = panels(out)
    assert "rect pane-2-grid 335.0 70.0 291.0 256.0" in p[0] and "cursor=resize-x" in p[0], p[0]
    assert "rect pane-2-grid 335.0" not in p[1] and "rect pane-2-grid 335.0" in p[2], p[1:3]
    assert "focus=1" in p[3] and "zoom=1" in p[3] and "rect pane-2-grid" not in p[3], p[3]
    assert "rect context-menu 140.0 120.0 158.0 185.0" in p[4], p[4]
    assert all("menu=false" in b for b in p[5:]), p[5:]

    out, _ = run(["type:L", "wait", "right:145:120", "press:158:135", "inspect",
                  "press:158:185", "inspect", "right:145:120", "press:158:240", "wait",
                  "move:300:186", "inspect", "move:615:215", "press:615:215", "wait",
                  "wait", "inspect", "right:90:17", "press:110:32", "inspect",
                  "right:90:17", "press:110:58", "inspect"], shell, log)
    p = panels(out)
    assert "menu=true" in p[0] and 'selection=""' in p[0], p[0]
    assert "menu=false" in p[1] and 'selection="line00' in p[1], p[1]
    assert "cursor=resize-y" in p[2] and "rect pane-2-grid 14.0 224.0" in p[2], p[2]
    assert "focus=1" in p[3] and "rect pane-2-grid" not in p[3], p[3]
    assert "focus=3 tabs=2" in p[4] and "focus=3 tabs=1" in p[5], p[4:]

    out, data = run(["type:Q", "wait", "inspect", "enter", "type:X", "wait", "inspect"], shell, log)
    p = panels(out)
    assert "alive=false" in p[0] and "pane-1-exited" in p[0], p[0]
    assert "focus=2" in p[1] and "alive=true" in p[1] and data == b"Q", (p[1], data)

    # Echo actual UTF-8 through a shell and compare shaped Lui run boundaries.
    out, _ = run(["type:echo aa猫犬Z", "enter", "wait", "probe:猫", "probe:犬", "probe:Z"],
                 "/bin/zsh", log)
    probes = [s.split() for s in out.splitlines() if s.startswith("probe ")]
    assert any(a[2] == "30.0" and a[4] == "15.0" and
               any(b[2:5] == ["45.0", a[3], "16.0"] for b in probes) and
               any(c[2:4] == ["61.0", a[3]] for c in probes) for a in probes), probes


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        shell = Path(tmp) / "fixture"
        shell.write_text("#!" + sys.executable + "\n" + FIXTURE)
        shell.chmod(0o700)
        test_palette(shell, Path(tmp) / "input")
        test(shell, Path(tmp) / "input")
    print("OK: headless terminal input, selection, tabs, panes, context menus and CJK layout")
