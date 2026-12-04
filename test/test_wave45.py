"""Wave 4/5 integration checks. Never use the real session or Notification Center."""

import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

APP = Path(__file__).resolve().parents[1] / "_build/default/src/main.exe"


def run(home, actions, *args, shell="/bin/zsh"):
    actions = ["wait", "wait", *actions]
    env = dict(os.environ, HOME=str(home), MLREX_HOME=str(home / ".mlrex"),
               SHELL=str(shell), MLREX_SCRIPT=",".join(actions), LC_ALL="en_US.UTF-8")
    p = subprocess.run([APP, "--headless", str(20 * len(actions) + 40),
                        "--width", "640", "--height", "340", *args],
                       env=env, cwd=home, capture_output=True, text=True, timeout=45)
    assert p.returncode == 0, (p.returncode, p.stderr, p.stdout[-2000:])
    return p.stdout, p.stderr


def find_and_settings(home):
    state = home / ".mlrex"
    state.mkdir()
    config = state / "config.json"
    config.write_text(json.dumps(dict(font_family="Monaco", font_size=16,
                                      scrollback_lines=250, theme="light",
                                      future={"enabled": True}), indent=2))
    # Raw PTY with both old and recent matches; it logs every byte of user
    # input, including accidental escapes or mouse reports under the bar.
    shell = home / "fixture"
    shell.write_text("#!" + sys.executable + r"""
import os, tty
tty.setraw(0)
os.write(1, b'\x1b[?1003h\x1b[?1006h')
rows=['old 猫HIT', 'also 猫hit', *['ordinary line']*45, 'W'*160+'終', 'new 猫hit']
os.write(1, '\r\n'.join(rows).encode())
while True:
    with open(os.environ['HOME']+'/input', 'ab', buffering=0) as f:
        v=os.read(0, 4096)
        if not v: break
        f.write(v)
""")
    shell.chmod(0o700)
    out, _ = run(home, [
        "cmd:f", "type:猫hit", "inspect", "style:猫", "enter", "inspect",
        "move:585:80", "press:585:80", "up:585:80", "inspect",
        "enter", "inspect", "shift-enter", "inspect", "shift-enter",
        "inspect", "press:560:80", "up:560:80", "inspect", "press:613:80",
        "up:613:80", "inspect", "cmd:f", "type:no such text", "inspect",
        "cmd:a", "type:" + "W"*160 + "終", "inspect", "cmd:f", "cmd:c",
        "type:junk", "cmd:a", "cmd:v", "inspect", "escape",
        "type:X", "wait", "palette", "type:Toggle Light/Dark Theme", "enter",
        "inspect"], shell=shell)
    assert "settings font=\"Monaco\" size=16 theme=light" in out
    assert re.findall(r"match=(\d+/\d+)", out) == [
        "1/3", "2/3", "3/3", "1/3", "3/3", "2/3", "1/3", "0/0", "1/1", "1/1"], out
    tops = [int(t) for t in re.findall(r"screen total=\d+ top=(\d+)", out)]
    assert tops[0] == 0 and tops[2] > 0 and tops[3] < tops[2], tops
    assert 'style bg="#ffb35c"' in out and 'style bg="#edda88"' in out, out
    assert 'font="Monaco, Menlo"' in out
    assert (home/"input").read_bytes() == b"X", (home/"input").read_bytes()
    assert out.count("rect find-bar 280.0 70.0 346.0 28.0") == 10, out
    assert json.loads(config.read_text()) == dict(font_family="Monaco", font_size=16,
            scrollback_lines=250, theme="dark", future={"enabled": True})


def pane_local_find(home):
    out, _ = run(home, ["split", "wait", "press:40:58", "up:40:58",
                        "type:echo LCUNIQUE", "enter", "wait", "press:425:58", "up:425:58",
                        "cmd:f", "type:lcunique", "inspect", "press:40:58", "up:40:58", "inspect",
                        "cmd:f", "type:lcunique", "inspect"])
    assert re.findall(r"match=(\d+/\d+)", out) == ["0/0", "1/2"], out
    bars = re.findall(r"rect find-bar ([\d.]+) 70.0 ([\d.]+) 28.0", out)
    assert len(bars) == 2 and float(bars[0][0]) > 320 and float(bars[1][0]) == 14, bars
    assert 'settings font="Menlo" size=13 theme=dark' in out


def persistence(home):
    cwd = home / 'work %20 "猫"'
    cwd.mkdir()
    session = home / ".mlrex/session.json"
    out, _ = run(home, ["type:cd -- " + shlex.quote(str(cwd)), "enter", "wait",
                       "rename", 'type:Build "猫"', "enter", "split", "wait",
                       "press:319:180", "move:423:180", "up:423:180",
                       "splitdown", "newtab", "cmd:1", "palette", "type:Zoom Pane", "enter",
                       "palette", "type:Save Session", "enter", "newtab",
                       "palette", "type:Restore Session", "enter", "wait", "inspect"], "--windows", "2")
    assert re.search(r"inspect active=0 focus=\d+ tabs=2 menu=false", out)
    stored = json.loads(session.read_text())
    assert stored["version"] == 1 and len(stored["windows"]) == 2
    w, other = stored["windows"]
    assert (w["width"], w["height"], w["active"], len(w["tabs"])) == (640, 340, 0, 2)
    assert len(other["tabs"]) == 1
    tab = w["tabs"][0]
    tree = tab["tree"]
    assert tab["title"] == 'Build "猫"' and tree["split"] == "right" and .6 < tree["ratio"] < .75
    assert tree["second"]["split"] == "down" and tree["second"]["second"]["pane"] == tab["focus"] == tab["zoom"]
    assert Path(tree["first"]["cwd"]).resolve() == cwd.resolve()
    assert session.stat().st_mode & 0o077 == 0

    # --restore and implicit restore both use the same file. Check the *new*
    # process's PWD, not just whether its saved metadata round-tripped.
    stored["focused_window"] = 1
    session.write_text(json.dumps(stored))
    out, _ = run(home, ["inspect", "palette", "type:Zoom Pane", "enter", "press:30:110", "up:30:110",
                        'type:pwd > "$HOME/actual"', "enter", "wait"], "--restore")
    assert re.search(r"inspect active=0 focus=\d+ tabs=2", out)
    assert Path((home/"actual").read_text().strip()).resolve() == cwd.resolve()
    assert json.loads(session.read_text())["focused_window"] == 1
    out, _ = run(home, ["inspect", "closewindow", "wait", "inspect"])
    assert re.findall(r"inspect active=0 focus=\d+ tabs=(\d+)", out) == ["2", "1"]
    assert len(json.loads(session.read_text())["windows"]) == 1
    run(home, ["newtab", "closewindow"])
    assert len(json.loads(session.read_text())["windows"][0]["tabs"]) == 2
    for bad in ('{"version":400}', '{"windows":['):
        session.write_text(bad)
        out, err = run(home, ["inspect"])
        assert "tabs=1" in out and "restore session:" in err
        assert session.read_text() == bad
    run(home, ["palette", "type:Save Session", "enter", "newtab"])
    assert len(json.loads(session.read_text())["windows"][0]["tabs"]) == 2


def notifications(home):
    # Real zsh preexec/precmd; synchronization files split output into separate
    # PTY reads. Only the headless clock advances, not the test's wall clock.
    wait_for = lambda name: f'while [[ ! -e "$HOME/{name}" ]]; do sleep .01; done; '
    out, _ = run(home, [
        "rename", "type:Build", "enter",
        "type:" + wait_for("quick") + 'echo short', "enter", "wait",
        "newtab", 'type:touch "$HOME/quick"', "enter", "wait", "wait", "cmd:1",
        "type:" + wait_for("one") + 'echo JOB-READY; sleep .03', "enter", "wait",
        "cmd:2", "advance:8", 'type:touch "$HOME/one"', "enter", "wait", "wait",
        # Same pane's explicit OSC within 30 seconds must be suppressed.
        "cmd:1", "type:" + wait_for("two") + r"printf '\e]9;suppressed\a'", "enter", "wait",
        "cmd:2", 'type:touch "$HOME/two"', "enter", "wait", "wait",
        "cmd:1", "type:" + wait_for("three") + r"printf '\e]777;notify;lint;passed\a'",
        "enter", "wait", "cmd:2", "advance:30", 'type:touch "$HOME/three"', "enter",
        "wait", "wait", "type:" + r"printf '\e]9;foreground\a'", "enter", "wait"])
    messages = [s for s in out.splitlines() if s.startswith("notification ")]
    assert len(messages) == 2 and all("Build" in m for m in messages), messages
    assert '"JOB-READY"' in messages[0] and '"lint: passed"' in messages[1], messages


if __name__ == "__main__":
    for check in (find_and_settings, pane_local_find, persistence, notifications):
        with tempfile.TemporaryDirectory() as directory:
            check(Path(directory))
    print("OK: find, theme/config, multi-window session/CWD restore, completion and OSC notifications")
