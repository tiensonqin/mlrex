"""Measure a real default-size macOS window; do not count the session daemon.

After `dune build`, run `python3 test/bench_startup_memory.py`. Pass --out DIR
to keep each /usr/bin/footprint and vmmap report. Requires a GUI login.
"""
import argparse
from pathlib import Path
import os
import re
import subprocess
import tempfile
import time


def wait_until(check, what):
    deadline = time.monotonic() + 10
    while not check():
        if time.monotonic() >= deadline:
            raise RuntimeError(f"timed out waiting for {what}")
        time.sleep(0.05)


def sample(proc, label, out):
    if proc.poll() is not None:
        raise RuntimeError(f"{label} exited with status {proc.returncode}")
    report = subprocess.check_output(
        ["/usr/bin/footprint", "-f", "bytes", "-p", str(proc.pid)], text=True)
    if out:
        (out / f"{label}.footprint").write_text(report)
        with (out / f"{label}.vmmap").open("w") as f:
            subprocess.run(["/usr/bin/vmmap", "-summary", str(proc.pid)],
                           stdout=f, check=True)
    metric = re.search(r"^\s*phys_footprint:\s*(\d+) B$", report, re.MULTILINE)
    if not metric:
        raise RuntimeError(f"no phys_footprint byte metric for {label} (PID {proc.pid})")
    return int(metric[1])


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()


def run(exe, index, ages, out):
    with tempfile.TemporaryDirectory(prefix="mlrex-mem-", dir="/tmp") as tmp:
        # Keep the normal shell and fonts; do not inherit scripted input or
        # diagnostic settings from an integration test launched in this shell.
        env = dict(os.environ, MLREX_HOME=tmp)
        for key in ("MLREX_SCRIPT", "MLREX_WRITE", "MLREX_RAWLOG",
                    "MLREX_DEBUG_ANIM", "MLREX_SLOWMO"):
            env.pop(key, None)
        with (Path(tmp) / "client.log").open("w+") as log:
            daemon = subprocess.Popen([exe, "--server"], env=env,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                wait_until((Path(tmp) / "server.sock").exists, "private server")
                client = subprocess.Popen([exe], env=env, stdout=log, stderr=log)
                try:
                    wait_until(lambda: "renderer=lui_metal" in
                               (Path(tmp) / "client.log").read_text(), "Metal window")
                    shown = time.monotonic()
                    worst = 0
                    for age in ages:
                        time.sleep(max(0, shown + age - time.monotonic()))
                        tag = f"{index}-{age}s"
                        gui = sample(client, f"{tag}-client", out)
                        srv = sample(daemon, f"{tag}-server", out)
                        print(f"{tag}: client={gui} bytes ({gui / 1e6:.2f} MB), "
                              f"server={srv} bytes ({srv / 1e6:.2f} MB)", flush=True)
                        worst = max(gui, worst)
                    return worst
                finally:
                    stop(client)
            finally:
                stop(daemon)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--exe", type=Path, default=Path(__file__).resolve().parents[1]
                   / "_build/default/src/main.exe")
    p.add_argument("--runs", type=int, default=3)
    p.add_argument("--ages", type=int, nargs="+", default=[5, 60],
                   help="seconds after showing the window (default: 5 60)")
    p.add_argument("--out", type=Path)
    a = p.parse_args()
    if a.out:
        a.out.mkdir(parents=True, exist_ok=True)
    if a.runs < 1:
        p.error("--runs must be positive")
    if min(a.ages) < 0:
        p.error("--ages must be nonnegative")
    samples = [run(a.exe.resolve(), i + 1, sorted(set(a.ages)), a.out) for i in range(a.runs)]
    if max(samples) > 40_000_000:
        raise SystemExit("client exceeded the 40 MB (decimal) budget")
