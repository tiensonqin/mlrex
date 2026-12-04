"""Run on a logged-in Mac with PyObjC Quartz and permission to post key events.

Unlike --headless, this exercises AppKit's lazily generated Window menu.
All keyboard events target only the GUI started here.
"""

from pathlib import Path
import subprocess
import tempfile
import time

from test_persist import APP, env, server, state, until


def check(home, quartz):
    def windows(pid):
        visible = quartz.CGWindowListCopyWindowInfo(
            quartz.kCGWindowListOptionOnScreenOnly, quartz.kCGNullWindowID)
        return {w["kCGWindowNumber"] for w in visible
                if w["kCGWindowOwnerPID"] == pid and w["kCGWindowLayer"] == 0}

    def chord(pid, key, modifiers):
        flags = 0

        def post(code, down):
            e = quartz.CGEventCreateKeyboardEvent(None, code, down)
            quartz.CGEventSetFlags(e, flags)
            quartz.CGEventPostToPid(pid, e)

        for code, flag in modifiers:
            flags |= flag
            post(code, True)
        post(key, True)
        post(key, False)
        for code, flag in reversed(modifiers):
            flags &= ~flag
            post(code, False)

    def floats():
        if not (home / "state/session.json").exists():
            return []
        return state(home)["windows"][0]["tabs"][0].get("floating", [])

    with server(home):
        gui = subprocess.Popen([APP, "--width", "640", "--height", "340"],
                               env=env(home, ["newfloat"]), cwd=home, stdout=subprocess.DEVNULL)
        try:
            until(lambda: floats() and windows(gui.pid), "floating pane did not appear")
            before = windows(gui.pid)
            cmd = (55, quartz.kCGEventFlagMaskCommand)
            # Neither the base nor the shifted Minimize equivalent should
            # minimize anything. Only Option-Command-M is a pane command.
            for modifiers in ([cmd], [cmd, (56, quartz.kCGEventFlagMaskShift)]):
                chord(gui.pid, 46, modifiers)
                time.sleep(1)
                assert windows(gui.pid) == before and not floats()[0]["minimized"]
            chord(gui.pid, 46, [cmd, (58, quartz.kCGEventFlagMaskAlternate)])  # Option-Command-M
            until(lambda: floats()[0]["minimized"], "SDL did not minimize the pane")
            time.sleep(1)  # Allow AppKit's asynchronous Dock animation to finish.
            assert windows(gui.pid) == before, "AppKit also minimized the window"
            chord(gui.pid, 12, [cmd])  # Command-Q must still use the native Quit item.
            assert gui.wait(timeout=5) == 0
        finally:
            if gui.poll() is None:
                gui.terminate()
            gui.wait(timeout=5)


if __name__ == "__main__":
    import Quartz
    with tempfile.TemporaryDirectory() as directory:
        check(Path(directory), Quartz)
    print("OK: Option-Command-M minimizes the pane, not the window; native Quit still works")
