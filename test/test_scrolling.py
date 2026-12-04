"""ADR 0001 through the native renderer, window router and private PTY server."""
import json
import math
from pathlib import Path
import re
import subprocess
import tempfile

from test_persist import args, env, palette, server, state


def drive(home, actions, step=30, width=720):
    result = subprocess.run(
        [*args(50 + step * len(actions)), "--width", str(width)],
        cwd=home, env=dict(env(home, actions), MLREX_SCRIPT_STEP=str(step)),
        capture_output=True, text=True, check=True, timeout=40)
    return [part.split("win=0 frame=", 1)[0] for part in result.stdout.split("inspect active=")[1:]]


def configure(home, width=300, mode="scrolling"):
    (home / "state/config.json").write_text(json.dumps(
        {"scroll_column_width": width, "default_layout": mode}))


def rect(view, name):
    return tuple(map(float, re.search(rf"^rect {name} (.+)$", view, re.M)[1].split()))


def layout(view):
    m = re.search(r"^layout=(\w+) offset=([-\d.]+) target=([-\d.]+) column_width=(\d+) columns=(.*)$",
                  view, re.M)
    return m[1], float(m[2]), float(m[3]), int(m[4]), m[5]


def check(view, columns, focus, offset=None):
    mode, cur, target, _, order = layout(view)
    assert mode == "scrolling" and order == columns and f"focus={focus} " in view, view
    if offset is not None:
        assert abs(target - offset) < 0.02 and abs(cur - offset) < 0.51, (offset, view)


def mode_tabs(home):
    first, = drive(home, ["inspect"])
    assert layout(first)[0] == "tiled"
    x, y, w, h = rect(first, "layout-indicator")
    click = f"press:{x + w / 2}:{y + h / 2}"
    a, b, c, d, e = drive(home, [
        "type:before=$$", "enter", "ctrl-shift-l", "inspect", click, "inspect",
        *palette("Toggle Layout"), "inspect", "newtab", "inspect", "cmd:1", "inspect",
        "type:test \"$before\" = \"$$\" && touch same-shell", "enter", "wait"])
    assert [layout(v)[0] for v in (a, b, c, d, e)] == [
        "scrolling", "tiled", "scrolling", "tiled", "scrolling"]
    assert "rect strip-scroll-indicator " not in a  # one column fits
    assert layout(a)[3] == math.ceil(80 * 0.6023 * 13) + 28 and (home / "same-shell").exists()
    saved = state(home)["windows"][0]["tabs"]
    assert [t["layout_mode"] for t in saved] == ["scrolling", "tiled"]


def order_undo(home):
    configure(home)
    a, b, c, d, e, f, g = drive(home, [
        "split", "splitdown", "splitup", "splitleft", "split", "inspect",
        "move-pane:right", "inspect", "focus:left", "move-pane:up", "inspect",
        "focus:down", "move-pane:down", "inspect", "closepane", "undo", "inspect",
        "focus:right", "move-pane:left", "closepane", "inspect", "undo", "inspect"])
    check(a, "1,5,6,2:4:3", 6)
    check(b, "1,5,2:4:3,6", 6)
    check(c, "1,5,4:2:3,6", 4)
    check(d, "1,5,4:3:2,6", 2)
    check(e, "1,5,4:3:7,6", 7)
    check(f, "1,5,4:3:7", 4)
    check(g, "1,5,8,4:3:7", 8)


def legacy_and_auto(home):
    # New-tab config must not reinterpret a legacy tab or its custom ratios.
    configure(home, width=0)
    tree = {"split": "down", "ratio": 0.65,
            "first": {"split": "right", "ratio": 0.4, "first": {"pane": 1}, "second": {"pane": 2}},
            "second": {"pane": 3}}
    (home / "state/session.json").write_text(json.dumps({
        "version": 1, "windows": [{"width": 2100, "height": 420, "active": 0,
            "tabs": [{"tree": tree, "focus": 2, "zoom": 0, "title": ""}]}]}))
    old, strip, back, new = drive(home, ["inspect", "layout", "inspect", "layout", "inspect",
                                         "newtab", "inspect"], width=2100)
    assert layout(old)[0] == layout(back)[0] == "tiled"
    for v in [strip, new]:
        assert layout(v)[0] == "scrolling" and layout(v)[3] == 700
    check(strip, "1:3,2", 2)
    assert rect(old, "pane-1-grid") == rect(back, "pane-1-grid")
    saved = state(home)["windows"][0]["tabs"][0]["tree"]
    assert saved["ratio"] == 0.65 and saved["first"]["ratio"] == 0.4


def viewport_and_routing(home):
    configure(home)
    order = "1,2,3,4"
    a, b, c, d, e, f, g, h, i, j = drive(home, [
        "split", "split", "split", "inspect", "focus:left", "inspect", "focus:left", "inspect",
        "focus:left", "inspect", "peek:right", "inspect",
        # Viewport [300,1020): window x=35 hits pane 2, not pane 1.
        "press:35:95", "up:35:95", "inspect", "right:335:95", "inspect", "escape",
        *palette("Focus Rightmost Column"), "inspect",
        *palette("Focus Leftmost Column"), "inspect",
        # Start [90,810); 14.4 SDL units = 144 Cocoa points, then snap 234 -> 300.
        "move:35:98", "wheel:14.4:0", "idle", "idle", "inspect"])
    for v, focus, px in [(a, 4, 480), (b, 3, 480), (c, 2, 300), (d, 1, 0),
                         (e, 1, 300), (f, 2, 300), (g, 3, 300),
                         (h, 4, 480), (i, 2, 90), (j, 2, 300)]:
        check(v, order, focus, px)
    assert "menu=true" in g
    assert rect(f, "pane-2-grid")[0] == 14 and "rect pane-1-grid " not in f
    assert rect(a, "strip-left-fade") == (0, 34, 12, 386)
    assert "rect strip-left-fade " not in c  # pane 2's prompt starts inside its own padding

    # Hover an unfocused grid. The vertical component must still scroll its
    # history and not change focus. Click after the wheel to inspect that PTY.
    p, q, r = drive(home, ["type:seq 1 160", "enter", "wait", "inspect",
                           "focus:right", "move:60:100", "wheel:4", "inspect",
                           "press:60:100", "up:60:100", "inspect"])
    top = lambda v: int(re.search(r"^screen total=\d+ top=(\d+)", v, re.M)[1])
    assert top(p) > 12 and top(r) == top(p) - 12, (p, q, r)
    assert layout(p)[2] == layout(q)[2] == layout(r)[2] == 300


def persistence_float(home):
    configure(home)
    first, floated, docked, before = drive(home, [
        "split", "splitdown", "split", "split", "type:saved=$$", "enter", "inspect",
        "float", "peek:left", "inspect", "dock", "idle", "inspect",
        "newfloat", "minimize", "peek:right", "peek:right", "inspect"])
    check(first, "1,2:3,4,5", 5, 480)
    check(floated, "1,2:3,4", 5)
    check(docked, "1,2:3,4,5", 5, 480)
    assert "rect floating-5 " in floated and "rect floating-5 " not in docked
    assert "minimized=true" in before
    tab = state(home)["windows"][0]["tabs"][0]
    assert tab["columns"] == [[1], [2, 3], [4], [5]] and tab["viewport_offset"] == 600

    def sessions(t):
        ids = {}
        def leaves(n):
            if "pane" in n:
                ids[n["pane"]] = n["session_id"]
            else:
                leaves(n["first"])
                leaves(n["second"])
        leaves(t["tree"])
        return [[ids[p] for p in stack] for stack in t["columns"]]

    restored, = drive(home, ["inspect"])
    back = state(home)["windows"][0]["tabs"][0]
    assert sessions(back) == sessions(tab) and "minimized=true" in restored
    assert back["floating"][0]["session_id"] == tab["floating"][0]["session_id"]
    assert layout(restored)[1] == min(480, tab["viewport_offset"])
    drive(home, ["peek:right", "peek:right", *palette("Focus Rightmost Column"),
                 'type:test "$saved" = "$$" && touch reattached', "enter", "wait"])
    assert (home / "reattached").exists()


def float_reflow(home):
    configure(home)
    settle = ["idle"] * 24
    actions = [a for cmd in ["split"]*4 + ["focus:left"]*4 + ["peek:right"]*2
               for a in [cmd, *settle]]
    before, first, anchored, early, later, end = drive(home, [
        *actions, "inspect", "float", "inspect", *settle, "inspect",
        # Pane 1 floated from entirely left of the viewport. Now detach
        # pane 4 (the middle visible column), outside the floating panel.
        "press:550:350", "up:550:350", "float", "inspect", "inspect", *settle, "inspect"], step=2)
    check(before, "1,2,3,4,5", 1, 600)
    for view in (first, anchored):
        check(view, "2,3,4,5", 1, 300)
        for pane in (3, 4, 5):
            assert rect(view, f"pane-{pane}-grid") == rect(before, f"pane-{pane}-grid")
    check(end, "2,3,5", 4, 180)
    # The new strip's viewport is legal immediately, but its cards spring
    # from their previous *screen* positions, not their new column indices.
    x = lambda v, pane: rect(v, f"pane-{pane}-grid")[0]
    assert 14 < x(early, 3) < x(later, 3) < x(end, 3) == 134
    assert 614 > x(early, 5) > x(later, 5) > x(end, 5) == 434
    for view in (early, later, end):
        assert rect(view, "floating-1") == rect(first, "floating-1")
        assert rect(view, "pane-5-grid")[1:] == rect(before, "pane-5-grid")[1:]


def headers_and_overlays(home):
    configure(home)
    edge, split, above, wheel, moved = drive(home, [
        "split", "split", "split", "move:120:160", "inspect",
        # Pane 3 begins at x=120 in the [480, 1200) viewport. Split its
        # header, not the identically positioned button on column 1.
        "press:330:56", "up:330:56", "inspect", "newfloat",
        "press:325:142", "up:325:142", "inspect", "wheel:4:0", "inspect",
        "peek:left", "inspect"])
    assert "cursor=resize" not in edge
    check(split, "1,2,3,5,4", 5)
    for v in [above, wheel, moved]:
        check(v, "1,2,3,5,4", 6)
        assert rect(v, "floating-6") == rect(above, "floating-6")
    assert layout(wheel)[1] == layout(above)[1] == layout(moved)[1] + 300


def fade_routing(home):
    configure(home)
    cut, clicked = drive(home, ["split", "split", "split", "inspect", "right:3:98", "inspect"])
    assert rect(cut, "strip-left-fade") == (0, 34, 12, 386)
    # At offset 480 even the first 3 points still route to the clipped pane 2.
    assert "menu=true" in clicked and "focus=2 " in clicked


def float_oversized(home):
    configure(home, width=800)
    settle = ["idle"] * 24
    before, panned, early, later, after = drive(home, [
        "split", *settle, "split", *settle, "inspect", "move:190:130", "wheel:2:0", "inspect",
        "float", "inspect", "inspect", *settle, "inspect"], step=2)
    check(before, "1,2,3", 3, 1600)
    check(panned, "1,2,3", 3, 1620)
    # Don't hold an out-of-range viewport until the wheel deadline. Let
    # the predecessor reflow immediately and settle with its prompt visible.
    for view in (early, later, after):
        check(view, "1,2", 3, 800)
    assert rect(early, "pane-2-grid")[0] < rect(later, "pane-2-grid")[0] < 14
    assert rect(after, "pane-2-grid") == rect(before, "pane-3-grid")


def snap_boundaries(home):
    configure(home)
    # Reachable stops are 0, 300 and 480 (not 600). Both directions use
    # one fifth of the *local* interval, including that shorter last one.
    deltas = [-35, -36.25, -59, -60, 90, 35, 36.25, -480, 390]
    expected = [480, 300, 300, 0, 300, 300, 480, 0, 480]
    views = drive(home, ["split", "split", "split", "move:35:98",
                         *(a for d in deltas for a in (f"wheel:{d/10}:0", "idle", "inspect"))])
    for view, px in zip(views, expected, strict=True):
        check(view, "1,2,3,4", 4, px)
    # Closing before the quiet deadline must save the same eventual stop.
    drive(home, ["move:190:130", "wheel:-4:0", "closewindow"], step=2)
    assert state(home)["windows"][0]["tabs"][0]["viewport_offset"] == 300


def motion(home):
    configure(home, width=200)
    settle = ["idle"] * 24
    a, b, c, d, e, f, g, h, i, first, second, held, snapping, interrupted, again, end, clicked = drive(home, [
        "split", *settle, "focus:left", "split", "inspect", "inspect", *settle, "inspect",
        "closepane", "inspect", "inspect", *settle, "inspect", "undo", *settle,
        "layout", "inspect", "inspect", *settle, "inspect",
        "layout", *settle, "split", *settle, "focus:right", *settle, "move:60:92",
        "wheel:-4.325:0", "inspect", "idle", "idle", "idle", "wheel:0.2:0", "inspect",
        "idle", "idle", "idle", "wheel:0:0.25", "idle", "idle", "idle", "inspect",
        "idle", "idle", "idle", "inspect", "wheel:-0.125:0", "inspect", "idle", "inspect", *settle, "inspect",
        "right:300:416", "inspect"], step=2)
    sibling = lambda v: rect(v, "pane-2-grid")[0]
    width = lambda v, pane: rect(v, f"pane-{pane}-grid")[2]
    assert 214 < sibling(a) < sibling(b) < sibling(c) == 414
    assert width(a, 3) < width(b, 3) < width(c, 3)
    assert sibling(c) > sibling(d) > sibling(e) > sibling(f) == 214
    assert width(c, 3) > width(d, 3) > width(e, 3) and "rect pane-3-grid " not in f
    assert 172 < width(g, 1) < width(h, 1) < width(i, 1)
    # The 720-point viewport starts at its trailing limit, 80. A sub-notch
    # reversal renews the quiet interval and biases the snap toward 80,
    # even though 38.75 is nearer 0. Interrupting it toward 0 reverses it.
    for view, pos in [(first, 36.75), (second, 38.75), (held, 38.75), (end, 0)]:
        assert layout(view)[1:3] == (pos, pos), view
        x, y, w, h = rect(view, "strip-scroll-indicator")
        assert (y, w, h) == (414, 644, 4) and abs(x - (2 + pos / 80 * 72)) <= .51
    assert 38.75 < layout(snapping)[1] < layout(snapping)[2] == 80
    stopped, target = layout(interrupted)[1:3]
    assert 38.75 < stopped == target < 80 and layout(again)[1:3] == (stopped, stopped)
    assert rect(second, "pane-2-grid")[0] == rect(first, "pane-2-grid")[0] - 2
    assert "menu=true" in clicked  # the thumb didn't swallow the right-click


if __name__ == "__main__":
    for case in [mode_tabs, legacy_and_auto, order_undo, viewport_and_routing, persistence_float, float_reflow,
                 float_oversized, headers_and_overlays, fade_routing, snap_boundaries, motion]:
        with tempfile.TemporaryDirectory() as temp, server(Path(temp)):
            case(Path(temp))
        print(f"OK: {case.__name__}")
