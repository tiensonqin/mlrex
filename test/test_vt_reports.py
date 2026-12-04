"""Vim-style probes must get one CPR, DA2 and DECRPM, even across reattachment."""
import tempfile
import textwrap
from pathlib import Path

from test_persist import gui, log_contains, server, state, until


def check(home):
    (home / "probe.py").write_text(textwrap.dedent(r"""
        import os, select, time, tty
        from pathlib import Path
        tty.setraw(0)
        Path('ready').touch()
        for i in range(3):
            while not Path(f'go{i}').exists(): time.sleep(.01)
            if i != 1:  # Probe 1 checks replay generated no input.
                os.write(1, b'\x1b[4;7H\x1b[6')
                time.sleep(.025)
                os.write(1, b'n\x1b[>c\x1b[?12l\x1b[?12$p')
            reply = bytearray()
            while select.select([0], [], [], .35)[0]:
                reply.extend(os.read(0, 1024))
            Path(f'reply{i}').write_bytes(reply)
        """))
    result = b"\x1b[4;7R\x1b[>1;0;0c\x1b[?12;2$y"
    def go(i, expected):
        (home / f"go{i}").touch()
        path = home / f"reply{i}"
        until(path.exists, f"probe {i} stalled")
        assert path.read_bytes() == expected, (i, path.read_bytes(), expected)
    with server(home), gui(home, ["type:python3 probe.py", "enter", "wait"]):
        until((home / "ready").exists, "probe didn't start")
        sid = state(home)["windows"][0]["tabs"][0]["tree"]["session_id"]
        go(0, result)
        (home / "gui.log").rename(home / "first-gui.log")
        with gui(home, ["wait", "inspect"]):
            until(lambda: log_contains(home, "alive=true"), "second GUI didn't attach")
            assert state(home)["windows"][0]["tabs"][0]["tree"]["session_id"] == sid
            go(1, b"")
            go(2, result)
    print("OK: split CPR, DA2 and mode query answered once; no answers on replay or duplicates with two views")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
