"""Tiled column viewports through the native renderer, wheel router and session server."""
import json
from pathlib import Path
import re
import tempfile

from test_persist import palette, server, state
from test_scrolling import drive, layout, rect


def configure(home, height):
    (home / "state/config.json").write_text(json.dumps(
        {"scroll_row_height": height, "scroll_column_width": 300}))


def column(view):
    match = re.search(r"^column_scroll rows=([\d:]+) offset=([-\d.]+) target=([-\d.]+) "
                      r"row_height=(\d+) viewport_height=(\d+)$", view, re.M)
    assert match, view
    return match[1], float(match[2]), float(match[3]), int(match[4]), int(match[5])


def check(view, rows, focus, offset, height=386, viewport=386):
    assert f"focus={focus} " in view, view
    assert column(view) == (rows, offset, offset, height, viewport), view


def toggle_auto(home):
    old, on, up, left, off = drive(home, [
        "split", "splitdown", "splitdown", "inspect", "ctrl-shift-s", "inspect",
        "focus:up", "inspect", "focus:left", "inspect", "focus:right",
        *palette("Toggle Column Scroll"), "inspect"])
    for v in [old, off]:
        assert "column_scroll " not in v and "rect column-scroll-indicator " not in v and layout(v)[0] == "tiled"
    for pane in range(1, 5):
        assert rect(old, f"pane-{pane}-grid") == rect(off, f"pane-{pane}-grid")
    for v, pane, offset in [(on, 4, 772), (up, 3, 386), (left, 1, 386)]:
        check(v, "2:3:4", pane, offset)
        assert rect(v, "pane-1-grid") == rect(old, "pane-1-grid")
        assert rect(v, f"pane-{4 if v == on else 3}-grid")[1:] == rect(old, "pane-1-grid")[1:]
        assert "rect pane-2-grid " not in v
    assert "column_scroll" not in state(home)["windows"][0]["tabs"][0]


def focus_follow(home):
    configure(home, 160)
    snapshots = drive(home, [
        "split", "splitdown", "splitdown", "splitdown", "ctrl-shift-s", "inspect",
        "focus:up", "inspect", "focus:up", "inspect", "focus:up", "inspect",
        "focus:down", "inspect", "focus:down", "inspect", "focus:left", "inspect",
        # Window y=370 now maps to strip y=464, inside row 4, not row 3.
        "right:510:370", "inspect", "escape",
        # Wheel over the other column does not disturb the viewport.
        "move:100:100", "wheel:-4", "inspect"])
    for v, (focus, offset) in zip(snapshots,
            [(5, 254), (4, 254), (3, 160), (2, 0), (3, 0), (4, 94), (1, 94),
             (4, 94), (4, 94)], strict=True):
        check(v, "2:3:4:5", focus, offset, height=160)
    assert "menu=true" in snapshots[-2]
    assert rect(snapshots[4], "pane-2-grid")[1] + 160 == rect(snapshots[4], "pane-3-grid")[1]


def nested_clip(home):
    # The containing stack needn't span the window. No input may leak to a
    # clipped row through the surrounding tiles or through a floating window.
    a, b, c, d, e, above = drive(home, [
        "splitdown", "split", "splitdown", "ctrl-shift-s", "inspect",
        "press:590:130", "up:590:130", "wheel:4", "inspect",
        "newfloat", "move:400:300", "wheel:4", "inspect", "closepane",
        "press:580:300", "up:580:300", "inspect", "focus:up", "inspect", "focus:up", "inspect"])
    for v, pane in [(a, 4), (b, 1), (c, 5), (d, 4)]:
        check(v, "3:4", pane, 386, viewport=192)
    check(e, "3:4", 3, 194, viewport=192)  # Oversized row, nearest visible slice.
    check(above, "3:4", 1, 194, viewport=192)
    assert rect(a, "pane-1-grid") == rect(b, "pane-1-grid") and "rect pane-3-grid " not in a


def wheels_and_history(home):
    configure(home, 220)
    a, b, c, d, e, f = drive(home, [
        "split", "splitdown", "splitdown", "ctrl-shift-s", "focus:up",
        "type:seq 1 150", "enter", "wait", "inspect",
        "move:520:130", "wheel:4", "inspect", "focus:down", "inspect",
        # Row 3 with history is now partially clipped. Shift explicitly
        # selects its scrollback; a normal wheel at the same pixel pans.
        "shift-wheel:2", "inspect", "wheel:9.6", "idle", "inspect",
        "press:520:130", "up:520:130", "inspect"])
    for v, pane, offset in [(a, 3, 220), (b, 3, 220), (c, 4, 274), (d, 4, 274),
                            (e, 4, 220), (f, 3, 220)]:
        check(v, "2:3:4", pane, offset, height=220)
    top = lambda view: int(re.search(r"^screen total=\d+ top=(\d+)", view, re.M)[1])
    assert top(a) > 18 and top(b) == top(a) - 12 and top(f) == top(a) - 18


def spring(home):
    settle = ["idle"] * 24
    a, b, c, d, e, held, snapping, end, clicked = drive(home, [
        "splitdown", *settle, "ctrl-shift-s", "inspect", "inspect", *settle, "inspect",
        # 216.25 Cocoa points, then another quarter point, before release.
        "move:190:130", "wheel:21.625", "inspect", "idle", "idle", "idle",
        "wheel:0.025", "inspect", "idle", "idle", "idle", "inspect",
        "idle", "idle", "inspect", *settle, "inspect", "press:716:90", "inspect"], step=2)
    assert 0 < column(a)[1] < column(b)[1] < column(c)[1] == 386
    assert column(a)[2] == column(b)[2] == 386
    for view, pos in [(d, 169.75), (e, 169.5), (held, 169.5), (end, 0)]:
        check(view, "1:2", 2, pos)
        x, y, w, h = rect(view, "column-scroll-indicator")
        assert (x, w, h) == (714, 4, 191) and abs(y - (36 + pos / 386 * 191)) <= .51
        assert re.search(r"^screen .* rows=21 ", view, re.M)
    assert 0 == column(snapping)[2] < column(snapping)[1] < 169.5
    check(clicked, "1:2", 1, 0)


def snap_boundaries(home):
    configure(home, 240)
    # Stops at 0, 240 and 334; positive SDL.y travels toward earlier rows.
    deltas = [18, 20, 47, 48, -72, -19]
    expected = [334, 240, 240, 0, 240, 334]
    views = drive(home, ["splitdown", "splitdown", "ctrl-shift-s", "move:190:130",
                         *(a for d in deltas for a in (f"wheel:{d/10}", "idle", "inspect"))])
    for view, px in zip(views, expected, strict=True):
        check(view, "1:2:3", 3, px, height=240)
    drive(home, ["move:190:130", "wheel:2", "closewindow"], step=2)
    assert state(home)["windows"][0]["tabs"][0]["column_scroll"]["offset"] == 240


def restore_and_horizontal(home):
    configure(home, 220)
    a, strip, ignored, back, other = drive(home, [
        "split", "splitup", "splitdown", "ctrl-shift-s", "inspect", "layout", "inspect",
        *palette("Toggle Column Scroll"), "inspect", "layout", "inspect", "focus:left",
        "newtab", "splitdown", "ctrl-shift-s", "inspect"])
    check(a, "3:4:2", 4, 54, height=220)
    for v in (strip, ignored):
        assert layout(v) == ("scrolling", 0, 0, 300, "1,3:4:2")
        assert rect(v, "pane-3-grid")[3] < rect(a, "pane-3-grid")[3]
    check(back, "3:4:2", 4, 54, height=220)
    check(other, "5:6", 6, 54, height=220)
    before = state(home)["windows"][0]["tabs"]
    assert [t["column_scroll"] for t in before] == [{"pane": 3, "offset": 54}, {"pane": 5, "offset": 54}]
    # Saved pane IDs are not runtime IDs. The first stack was built with a
    # split-up, so after hydration its representative is 2 rather than 3.
    t2, t1, switched = drive(home, ["inspect", "cmd:1", "inspect", "ctrl-shift-s", "inspect"])
    check(t1, "2:3:4", 1, 54, height=220)
    assert column(t2)[1:] == (54, 54, 220, 386)
    check(switched, "1", 1, 0, height=220)
    assert "rect column-scroll-indicator " not in switched  # enabled, but this row fits
    assert "rect pane-4-grid " in switched
    after = state(home)["windows"][0]["tabs"]
    assert before[0]["tree"]["second"]["first"]["first"]["session_id"] == \
        after[0]["tree"]["second"]["first"]["first"]["session_id"]
    assert after[1]["column_scroll"]["offset"] == 54


def surviving_anchor(home):
    a, b, c, closed = drive(home, [
        "split", "ctrl-shift-s", "splitdown", "splitdown", "focus:up", "focus:up",
        "inspect", "float", "inspect", "dock", "idle", "inspect",
        "press:270:100", "up:270:100", "closepane", "idle", "inspect"])
    check(a, "2:3:4", 2, 0)
    check(b, "3:4", 2, 0)
    assert column(c)[0] == "3:4"
    check(closed, "4", 1, 0)
    assert state(home)["windows"][0]["tabs"][0]["column_scroll"]["pane"] == 4


def headers_and_dividers(home):
    internal, external, added = drive(home, [
        "split", "splitdown", "splitdown", "ctrl-shift-s", "focus:left",
        "move:500:227", "inspect", "move:360:190", "inspect",
        # The header is on the third row, even though screen y is just 56.
        "press:655:56", "up:655:56", "inspect"])
    assert "cursor=resize" not in internal and "cursor=resize-x" in external
    check(added, "2:3:4:5", 5, 1158)


if __name__ == "__main__":
    for case in (toggle_auto, focus_follow, nested_clip, wheels_and_history, spring, snap_boundaries,
                 restore_and_horizontal, surviving_anchor, headers_and_dividers):
        with tempfile.TemporaryDirectory() as tmp, server(Path(tmp)):
            case(Path(tmp))
        print(f"OK: {case.__name__}")
