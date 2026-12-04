"""OSC 7577 against real PTYs, the persistence daemon and the headless renderer.

Run `python3 test/test_osc7577.py` after `dune build` on macOS, as a normal user.
"""
import base64
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import struct
import subprocess
import sys
import tempfile
import time

import test_persist as harness

HERE = Path(__file__).resolve()
EMITTER = HERE.with_name("osc7577-report.sh")
ARGS = ["resume-fixture", "", "two words", "'\"\\", "$(echo literal);", "λ", "--"]


def env(home, actions=(), shell="/bin/zsh"):
    return dict(os.environ, MLREX_HOME=str(home / "state"), HOME=str(home),
                MLREX_SCRIPT=",".join(actions), SHELL=shell, ZDOTDIR=str(home), TMPDIR=str(home),
                OSC7577_TOKEN="must-not-inherit-this-token")


def init(home):
    state = home / "state"
    state.mkdir(mode=0o700)
    (state / "config.json").write_text('{"resume_policy":"verify-mac-only"}')
    (home / ".zshrc").write_text("")


def signed(body, token):
    mac = hashlib.sha256(body + b":" + token.encode()).hexdigest().encode()
    return b"\x1b]7577;" + body + b":mac=" + mac


def worker(mode):
    if mode == "off":
        assert "OSC7577_TOKEN" not in os.environ
        print("OFF", flush=True)
        return
    token = os.environ["OSC7577_TOKEN"]
    assert re.fullmatch("[0-9a-f]{32}", token)
    pid = os.getpid()
    if mode == "report":
        os.chdir("project")
        os.write(1, b"\r\nBEFORE")
        subprocess.run(["/bin/sh", EMITTER, str(pid), *ARGS], check=True)
        os.write(1, b"AFTER\r\n")
        sys.stdin.readline()
        return
    now = int(time.time()) - 5
    print("READY", flush=True)
    for op in map(str.strip, sys.stdin):
        if op == "quit":
            return
        if op == "export":
            owner = json.loads(Path("state/resume/matrix.json").read_bytes())["pid"]
            body = f"pid={owner}:time={int(time.time())}:clear=1".encode()
            Path("sibling-report").write_bytes(signed(body, token) + b"\x07")
            print("ACK", flush=True)
            continue
        if op == "import":
            os.write(1, Path("sibling-report").read_bytes())
            print("ACK", flush=True)
            continue
        fields = f"pid={pid}:time={now}:".encode()
        value = {
            "set": b"ext=z:need=time,mac:argv=YWJj,,WA",
            "forged": b"clear=1", "stale": b"clear=1", "older": b"clear=1",
            "large": b"argv=eA:ext=" + b"A"*8192, "badargv": b"argv=Li9ydW4=",
            "badcwd": b"argv=eA:cwd=cHJvamVjdA", "padding": b"argv=eA=",
            "control": b"argv=eA,woA=", "utf8": b"argv=/w==",
            "duplicate": b"extra=y:extra=z:argv=eA", "unknown": b"need=extra:argv=eA",
            "clear": b"clear=1", "both": b"clear=1:argv=eA", "partial": b"clear=1",
            "limit": b"argv=eA" + b","*63, "too-many": b"argv=eA" + b","*128,
            "other": b"clear=1",
        }[op]
        if op in ("stale", "older"):
            fields = fields.replace(str(now).encode(), str(now - (61 if op=="stale" else 1)).encode())
        if op == "other":
            fields = fields.replace(f"pid={pid}".encode(), b"pid=1")
        msg = signed(fields + value, "wrong" if op == "forged" else token)
        if op == "partial":
            msg = msg[:-8] + b"\x1b[0m"  # Aborted OSC followed by a real CSI.
        else:
            msg += b"\x07" if op in ("set", "clear") else b"\x1b\\"
        # Force boundaries in the introducer, body and ESC-backslash terminator.
        for part in (msg[:1], msg[1:4], msg[4:7], msg[7:-1], msg[-1:]):
            os.write(1, part)
            time.sleep(.002)
        print("ACK", flush=True)


def matrix(home):
    init(home)
    record = home / "state/resume/matrix.json"
    argv = [sys.executable, str(HERE), "worker", "matrix"]
    with harness.server(home), harness.peer(home) as s:
        sid = create(s, home, "matrix", argv)

        def wait(needle):
            b = b""
            while needle not in b:
                tag, payload = harness.recv(s)
                assert tag in (b"O", b"R"), (tag, b)
                b += payload[len(sid)+4:]
            assert b"7577;" not in b and b":mac=" not in b, b

        def send(op):
            s.sendall(harness.frame(b"W", sid + harness.string(op + "\n")))
            wait(b"ACK\r\n")

        wait(b"READY\r\n")
        send("set")
        assert json.loads(record.read_text())["argv"] == ["abc", "", "X"]
        original = record.read_bytes()
        # Correct MAC under a sibling PTY's token, valid PID/time in ours:
        # it still cannot clear our record when replayed on this very tty.
        with harness.peer(home) as sibling:
            k = create(sibling, home, "sibling", argv)
            wait_output(sibling, k, b"READY\r\n")
            sibling.sendall(harness.frame(b"W", k + harness.string("export\n")))
            wait_output(sibling, k, b"ACK\r\n")
        for op in ("forged", "import", "older", "stale", "partial", "large", "other"):
            send(op)
            assert record.read_bytes() == original, op
        for op in ("badargv", "badcwd", "padding", "control", "utf8", "duplicate",
                   "unknown", "both", "too-many", "clear"):
            send(op)
            assert not record.exists(), op
            send("set")
        send("limit")
        assert len(json.loads(record.read_bytes())["argv"]) == 64
        s.sendall(harness.frame(b"K", sid) + harness.frame(b"P"))
        assert harness.recv(s)[0] == b"p"
        assert not record.exists()
    print("OK: split BEL/ST reports, ignored vs rejected, clear, limits and intentional close")


def create(s, home, name, argv):
    sid = harness.string(name)
    payload = sid + harness.string(str(home)) + struct.pack(">III", 80, 24, len(argv))
    s.sendall(harness.frame(b"C", payload + b"".join(map(harness.string, argv))) +
              harness.frame(b"A", sid))
    while True:
        tag, data = harness.recv(s)
        if tag == b"a":
            assert data.startswith(sid)
            break
        # A previous subscription on this socket can have pending output.
        assert tag in (b"O", b"R", b"X") and not data.startswith(sid), (tag, name)
    return sid


def wait_output(s, sid, text):
    b = b""
    while text not in b:
        tag, payload = harness.recv(s)
        assert tag in (b"O", b"R"), (tag, b)
        b += payload[len(sid)+4:]


def protections(home):
    init(home)
    root = home / "state"
    records = root / "resume"
    config = root / "config.json"
    # A nested terminal cannot leak its parent's token, even when disabled.
    config.unlink()
    for insecure in (False, True):
        if insecure:
            config.write_text('{"resume_policy":"verify-mac-only"}')
            config.chmod(0o666)
        with harness.server(home), harness.peer(home) as s:
            sid = create(s, home, "off", [sys.executable, str(HERE), "worker", "off"])
            wait_output(s, sid, b"OFF\r\n")
            assert not records.exists()
    config.chmod(0o600)
    with harness.server(home), harness.peer(home) as s:
        sid = create(s, home, "owner", [sys.executable, str(HERE), "worker", "matrix"])
        wait_output(s, sid, b"READY\r\n")
        s.sendall(harness.frame(b"W", sid + harness.string("set\n")))
        wait_output(s, sid, b"ACK\r\n")
        saved = json.loads((records / "owner.json").read_bytes())
        s.sendall(harness.frame(b"W", sid + harness.string("quit\n")))
        while harness.recv(s)[0] != b"X":
            pass
        assert (records / "owner.json").exists(), "no shutdown grace"
        harness.until(lambda: not (records / "owner.json").exists(), "exited owner retained")

    # Prepared on-disk fixtures exercise the second trust boundary: restart
    # must not rely solely on having checked the report in the old daemon.
    with harness.server(home), harness.peer(home) as s:
        for kind in ("uid", "unsafe", "missing", "symlink", "indirect-cwd", "sh", "bash"):
            record = dict(saved, argv=["/usr/bin/touch", str(home / kind)], cwd=str(home))
            f = records / (kind + ".json")
            if kind == "uid":
                record["uid"] = 0
            elif kind in ("missing", "indirect-cwd"):
                record.update(cwd=str(home / "gone"), explicit=kind=="missing")
            f.write_text(json.dumps(record))
            f.chmod(0o644 if kind == "unsafe" else 0o600)
            if kind == "symlink":
                target = records / "protected"
                f.rename(target)
                f.symlink_to(target)
            shell = "/bin/bash" if kind=="bash" else "/bin/sh"
            sid = create(s, home, kind, [shell])
            assert not f.exists()
            if kind in ("sh", "bash", "indirect-cwd"):
                harness.until((home / kind).exists, "POSIX shell fallback did not exec")
            else:
                # Prove the fallback was an ordinary interactive shell, not
                # a failed resume process which happened not to write a file.
                marker = home / (kind + "-shell")
                s.sendall(harness.frame(b"W", sid + harness.string(f"echo ok > {shlex.quote(str(marker))}\n")))
                harness.until(marker.exists, "did not return to ordinary shell")
                assert not (home / kind).exists()
    print("OK: default-off and insecure config; observed owner exit/grace; UID, file mode, "
          "symlink, missing cwd checks; bash/sh first-process fallback")


def restart(home):
    init(home)
    project = home / "project"
    project.mkdir()
    bindir = home / "bin"
    bindir.mkdir()
    fixture = bindir / "resume-fixture"
    fixture.write_text(f"#!{sys.executable}\n" + """
import json, os, sys
from pathlib import Path
with (Path.home() / "receipt").open("a") as f:
    print(json.dumps([sys.argv[1:], os.getcwd(), os.environ.get("STARTUP"),
                      os.getpgrp()==os.tcgetpgrp(0), os.getppid()]), file=f)
""")
    fixture.chmod(0o700)
    for dot, expr in ((".zshenv", "env"), (".zprofile", "${STARTUP}:profile"),
                      (".zlogin", "${STARTUP}:login")):
        (home / dot).write_text(f'export STARTUP="{expr}"\n')
    (home / ".zshrc").write_text("""
export PATH="$HOME/bin:$PATH" STARTUP="${STARTUP}:rc"
resume-fixture() { print WRONG-function > "$HOME/wrong"; }
test_prompt() { export STARTUP="${STARTUP%:prompt}:prompt"; }
precmd_functions+=(test_prompt)
""")
    cmd = shlex.join([sys.executable, str(HERE), "worker", "report"])
    with harness.server(home) as daemon:
        out = harness.run(home, ["type:" + cmd, "enter", *(["wait"]*8), "probe:BEFOREAFTER"])
        assert 'probe "BEFOREAFTER"' in out, out
        sid = harness.state(home)["windows"][0]["tabs"][0]["tree"]["session_id"]
        record = home / f"state/resume/{sid}.json"
        r = json.loads(record.read_bytes())
        assert r["uid"] == os.getuid() and r["argv"] == ARGS and r["cwd"] == str(project)
        assert (record.stat().st_mode | record.parent.stat().st_mode) & 0o077 == 0
        out = harness.run(home, ["wait", "probe:BEFOREAFTER"])
        assert 'probe "BEFOREAFTER"' in out and not (home / "receipt").exists()
        daemon.kill()
        daemon.wait(timeout=5)
    out = harness.run(home, [*(["wait"]*5), "type:echo $$ > \"$HOME/parent.pid\"", "enter", "wait"])
    receipts = (home / "receipt").read_text().splitlines()
    assert len(receipts)==1 and not (home / "wrong").exists(), (receipts, out)
    args, cwd, startup, foreground, parent = json.loads(receipts[0])
    assert (args, cwd, startup, foreground) == (
        ARGS[1:], str(project), "env:profile:rc:login:prompt", True), receipts
    assert int((home / "parent.pid").read_text()) == parent, "expected return to interactive zsh"
    assert not record.exists() and not list(record.parent.glob(".once-*"))
    # No new report: another daemon restart cannot run this command twice.
    with harness.peer(home) as s:
        s.sendall(harness.frame(b"Q"))
    harness.until(lambda: not (home / "state/server.sock").exists(), "daemon still up")
    harness.run(home, ["wait", "inspect", *harness.palette("Kill Session Server"), "wait"])
    assert (home / "receipt").read_text().splitlines() == receipts
    print("OK: headless Ghostty render + live reattach; SIGKILL daemon; one foreground job "
          "after zsh startup and prompt hooks with exact argv/cwd; no retry")


if __name__ == "__main__":
    if sys.argv[1:2] == ["worker"]:
        worker(sys.argv[2])
    else:
        harness.env = env
        for test in (matrix, protections, restart):
            with tempfile.TemporaryDirectory() as d:
                test(Path(d).resolve())
