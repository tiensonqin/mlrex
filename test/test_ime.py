"""Headless SDL3 geometry readback + raw PTY composition/commit checks."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "_build/default/src/main.exe"
FIXTURE = r"""
import os, tty
tty.setraw(0)
os.write(1, b'\x1b[2J\x1b[H')
with open(os.environ['INPUT_LOG'], 'ab', buffering=0) as f:
    while True:
        data = os.read(0, 4096)
        if not data:
            break
        f.write(data)
        os.write(1, data.replace(b'#', b'\x1b[4;12H'))
"""


def run(home, actions):
    shell = home / "fixture"
    shell.write_text("#!" + sys.executable + "\n" + FIXTURE)
    shell.chmod(0o700)
    received = home / "bytes"
    received.write_bytes(b"")
    actions = ["wait", "wait", *actions]
    env = dict(os.environ, HOME=str(home), SHELL=str(shell), INPUT_LOG=str(received),
               MLREX_HOME="", MLREX_SCRIPT=",".join(actions),
               DYLD_LIBRARY_PATH=str(ROOT / "lib"), LC_ALL="en_US.UTF-8")
    p = subprocess.run([APP, "--headless", str(20*len(actions)+20), "--width", "640",
                        "--height", "340"], cwd=home, env=env, capture_output=True,
                       text=True, timeout=60, check=True)
    assert "headless done" in p.stdout, p.stderr
    # Not mlrex's calculation/cache: ime-area reads back SDL_GetTextInputArea.
    areas = [tuple(map(int, a)) for a in re.findall(
        r"^ime-area (-?\d+) (-?\d+) (\d+) (\d+) cursor=0 active=true$", p.stdout, re.M)]
    assert len(areas) == actions.count("ime-area"), p.stdout
    return p.stdout, received.read_bytes(), areas


def check_input(home):
    out, received, areas = run(home, [
        "ime-area", "type:#", "wait", "ime-area",
        "editing:nih", "inspect", "ime-area", "backspace", "left", "escape", "enter",
        # Cocoa unmarks before insertText. The selection's Return must not submit.
        "editing:ni", "editing:", "type:你한あ", "wait", "ime-area", "inspect",
        # Also allow a commit without a preceding empty preedit.
        "editing:marked", "type:終", "backspace", "enter", "left", "type:a",
        "editing:cancel", "editing:", "backspace", "wait",
    ])
    assert received == b"#" + "你한あ終".encode() + b"\x7f\r\x1b[Da\x7f", received
    origin, moved, composing, committed = areas
    assert origin == (14, 70, 8, 16), areas
    # CSI 4;12H = zero-based row 3, col 11; each committed CJK cell is wide.
    assert composing == moved == (100, 118, 8, 16) and committed == (147, 118, 8, 16), areas
    assert re.findall(r"^rect ime-preedit ([\d.]+) ([\d.]+)", out, re.M) == [("100.0", "118.0")], out


def check_focus(home):
    out, received, areas = run(home, [
        "type:#", "wait", "split", "wait", "wait", "ime-area",
        "editing:abandoned", "press:21:140", "up:21:140", "inspect", "ime-area",
        "type:X", "wait", "float", "wait", "editing:float", "inspect", "ime-area",
        "newtab", "wait", "ime-area", "nexttab", "ime-area",
    ])
    right, left, floating, new_tab, back = areas
    assert right == (335, 70, 8, 16) and left == (100, 118, 8, 16), areas
    assert received == b"#X" and new_tab == (14, 70, 8, 16), (received, areas)
    assert floating == back and floating[:2] != left[:2], areas
    marks = re.findall(r"^rect ime-preedit ([\d.]+) ([\d.]+)", out, re.M)
    assert [tuple(map(float, p)) for p in marks] == [floating[:2]], (marks, areas)


def manual():
    """Run inside a real mlrex pane; no synthetic keyboard or input-source changes."""
    import termios
    import tty

    fd = sys.stdin.fileno()
    saved = termios.tcgetattr(fd)
    history = b""
    position = 0
    try:
        tty.setraw(fd)
        os.write(1, b"\x1b[?1049h\x1b[2J")
        while True:
            cols, rows = os.get_terminal_size(fd)
            row, col = [(rows//3, cols//4), (2*rows//3, 2*cols//3)][position]
            status = "PTY bytes: " + history.hex(" ")
            help_line = "Compose here. Tab: move cursor. Ctrl-C: quit."
            os.write(1, ("\x1b[H\x1b[2K" + help_line[:cols-1] + "\x1b[2;1H\x1b[2K"
                         + status[:cols-1] + f"\x1b[{max(3,row)};{max(1,col)}H").encode())
            data = os.read(fd, 1024)
            if not data or data == b"\x03":
                break
            if data == b"\t":
                position = 1 - position
            history = (history + data)[-max(1, (cols-12)//3):]
    finally:
        termios.tcsetattr(fd, termios.TCSADRAIN, saved)
        os.write(1, b"\x1b[?1049l")


if __name__ == "__main__":
    if sys.argv[1:] == ["--manual"]:
        manual()
    else:
        for check in (check_input, check_focus):
            with tempfile.TemporaryDirectory() as tmp:
                check(Path(tmp))
        print("OK: SDL3 candidate area, marked-text overlay, focus and UTF-8 PTY input")
