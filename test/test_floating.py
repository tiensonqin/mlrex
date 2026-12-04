"""Native layout, input and session regression checks for floating panes."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

APP = Path(__file__).resolve().parents[1] / "_build/default/src/main.exe"


def run(home, actions, step=20):
    env = dict(os.environ, HOME=str(home), MLREX_HOME=str(home / ".mlrex"),
               SHELL="/bin/zsh", MLREX_SCRIPT=",".join(actions), MLREX_SCRIPT_STEP=str(step))
    result = subprocess.run([APP, "--headless", str(50 + len(actions)*step),
                             "--width", "640", "--height", "340"], cwd=home,
                            env=env, capture_output=True, text=True, timeout=45, check=True)
    return [s.split("win=0 frame=", 1)[0] for s in result.stdout.split("inspect active=")[1:]]


def rect(snapshot, name):
    return tuple(map(float, re.search(rf"^rect {name} (.*)$", snapshot, re.M)[1].split()))


def palette(command):
    return ["palette", "type:" + command, "enter"]


def routing_and_persistence(home):
    snaps = run(home, ["split", "wait", *palette("New Floating Pane"), "newfloat",
                       # The top terminal covers the tiled divider. A grid drag
                       # must neither move that divider nor select the back pane.
                       "press:319:174", "move:420:178", "up:420:178", "inspect",
                       # Drag the exposed header of the lower panel to raise it.
                       "press:50:80", "move:150:100", "up:150:100", "press:250:150", "up:250:150",
                       "inspect", "cmd-alt-m", "inspect", "press:30:320", "up:30:320", "wait",
                       "inspect", "closepane", "undo", "inspect",
                       *palette("Minimize All Floating Panes"), "inspect",
                       *palette("Restore All Floating Panes"), "inspect",
                       "press:250:150", "up:250:150", "cmd-alt-enter", "wait", "inspect",
                       *palette("Float Pane"), *palette("Minimize Pane"), "inspect"])
    front, raised, mini, restored, undone, all_mini, all_back, docked, saved = snaps
    assert "focus=4 " in front and rect(front, "pane-2-grid")[0] == 337
    assert "focus=3 " in raised and rect(raised, "floating-3") == (132, 78, 426, 204)
    assert "layer=3 minimized=false" in raised and rect(raised, "pane-2-grid")[0] == 337
    assert "focus=1 " in mini and "rect pane-3-grid" not in mini
    assert rect(mini, "floating-3")[2:] == (140, 26)
    assert "focus=3 " in restored and rect(restored, "floating-3") == rect(raised, "floating-3")
    assert "focus=5 " in undone and rect(undone, "floating-5") == rect(raised, "floating-3")
    assert all_mini.count("minimized=true") == all_back.count("minimized=false") == 2
    assert "rect floating-5 " not in docked and "rect pane-5-grid" in docked
    assert "float pane=5 " in saved and saved.count("minimized=true") == 1

    session = home / ".mlrex/session.json"
    snapshot = json.loads(session.read_text())
    tab = snapshot["windows"][0]["tabs"][0]
    assert snapshot["version"] == 2 and tab["tree"]["split"] == "right"
    props = ("x", "y", "width", "height", "layer", "minimized")
    geometry = lambda t: [tuple(p[k] for k in props) for p in t["floating"]]
    original = geometry(tab)
    revived, = run(home, ["inspect"])
    assert revived.count("minimized=true") == revived.count("minimized=false") == 1
    assert geometry(json.loads(session.read_text())["windows"][0]["tabs"][0]) == original


def only_floating(home):
    state = home / ".mlrex/session.json"
    # A lone live shell moves between the overlay and tiles without losing
    # process state. Hiding every pane must not direct typing to a capsule.
    snaps = run(home, ["type:before=$$", "enter", "cmd-alt-enter", "cmd-alt-m",
                       "type:touch hidden", "enter", "inspect", "restore",
                       'type:if [[ $before == $$ ]]; then touch intact; fi', "enter",
                       *palette("Dock Pane"), "inspect", "cmd-alt-enter", "minimize"])
    assert "focus=0 " in snaps[0] and "rect pane-1-grid" not in snaps[0]
    assert "focus=1 " in snaps[1] and "rect floating-1" not in snaps[1]
    assert (home / "intact").exists() and not (home / "hidden").exists()
    saved = json.loads(state.read_text())["windows"][0]["tabs"][0]
    assert saved["tree"] is None and saved["focus"] == 0 and saved["floating"][0]["minimized"]
    hidden, restored = run(home, ["inspect", "press:24:319", "up:24:319", "wait", "inspect"])
    assert "focus=0 " in hidden and "focus=0 " not in restored and "minimized=false" in restored


def motion(home):
    # Two deterministic 60Hz frames between commands. Probe the *painted*
    # capsule during travel, well away from its target in the bottom row.
    first, second, restored, dragged, docking, landed = run(home, [
        "float", "minimize", "inspect", "inspect", "press:50:232", "up:50:232",
        "inspect", *(["idle"] * 15), "press:55:82", "move:165:132", "inspect", "up:165:132",
        "dock", "inspect", *(["idle"] * 20), "inspect"], step=2)
    assert 58 < rect(first, "floating-1")[1] < rect(second, "floating-1")[1] < 306
    assert "minimized=false" in restored and 58 < rect(restored, "floating-1")[1] < 306
    assert rect(dragged, "floating-1")[:2] == (142, 108)
    assert 0 < rect(docking, "floating-1")[0] < 142
    assert "rect floating-1" not in landed and "rect pane-1-grid 16.0 72.0" in landed


def bounds_and_tabs(home):
    left, right, other, hidden, back = run(home, [
        "newfloat", "press:55:82", "move:-900:900", "up:-900:900", "inspect",
        # Grab the bit of title that is still on screen at the left edge.
        "press:12:327", "move:900:-100", "up:900:-100", "inspect", "minimizeall",
        "newtab", "newfloat", "inspect", "cmd:1", "inspect", "restoreall", "cmd:2", "inspect"])
    x,y,w,_ = rect(left, "floating-2")
    assert x < 0 and x+w >= 100 and y == 300
    assert rect(right, "floating-2")[:2] == (580, 34)
    assert "float pane=4 " in other and "float pane=2 " not in other
    assert hidden.count("minimized=true") == 1 and "float pane=4 " not in hidden
    assert back.count("minimized=false") == 1 and "float pane=2 " not in back


if __name__ == "__main__":
    for check in (routing_and_persistence, only_floating, motion, bounds_and_tabs):
        with tempfile.TemporaryDirectory() as directory:
            check(Path(directory))
    print("OK: floating input/layers, shortcuts, capsules, process identity, undo, sessions and motion")
