#!/usr/bin/env python3
"""Run `quint verify --backend=tlc` for one or more (instance, property) pairs
and print one summary line per run: result, distinct states, depth, wall time.

Usage: python3 scripts/check.py [--minutes N] [--temporal] MAIN:PROP [MAIN:PROP ...]

Each run's full TLC log is kept in states/<MAIN>.<PROP>.log (git-ignored).
A run past --minutes (default 30) is killed and reported as TIMEOUT, with the
last progress line TLC printed. A run is also stopped (reported as DISK) when
less than 10 GB of disk is left: TLC spills its queue of unexplored states to
disk, tens of GB for the larger instances. TLC's working files go to
states/tmp-<pid>/ and are removed after every run, killed or not (Quint removes them
only when TLC exits by itself).
"""
import os
import re
import shutil
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MIN_FREE = 10 * 1024 ** 3


def find_file(main):
    """The .qnt file (wal_feed.qnt or configs/*.qnt) that defines `main`."""
    candidates = ["wal_feed.qnt"] + sorted(
        os.path.join("configs", f) for f in os.listdir(os.path.join(HERE, "configs")) if f.endswith(".qnt"))
    for rel in candidates:
        if re.search(r"^module " + re.escape(main) + r" \{", open(os.path.join(HERE, rel)).read(), re.M):
            return rel
    raise SystemExit(f"no module {main}")


def run(main, prop, minutes, temporal):
    os.makedirs(os.path.join(HERE, "states"), exist_ok=True)
    safe = re.sub(r"[^A-Za-z0-9_.]+", "_", prop)
    log = os.path.join(HERE, "states", f"{main}.{safe}.log")
    flag = "--temporal" if temporal else "--invariant"
    cmd = ["npx", "quint", "verify", find_file(main), f"--main={main}", f"{flag}={prop}",
           "--backend=tlc", "--tlc-config=tlc.json"]
    tmp = os.path.join(HERE, "states", f"tmp-{os.getpid()}")
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    env = dict(os.environ, TMPDIR=tmp)
    start = time.time()
    stopped = None
    with open(log, "w") as out:
        out.write(" ".join(cmd) + "\n")
        out.flush()
        proc = subprocess.Popen(cmd, cwd=HERE, stdout=out, stderr=subprocess.STDOUT,
                                start_new_session=True, env=env)
        while proc.poll() is None:
            if time.time() - start > minutes * 60:
                stopped = "TIMEOUT"
            elif shutil.disk_usage(tmp).free < MIN_FREE:
                stopped = "DISK"
            if stopped:
                os.killpg(proc.pid, 9)
                proc.wait()
                break
            time.sleep(1)
    shutil.rmtree(tmp, ignore_errors=True)
    wall = time.time() - start
    text = open(log).read()
    finished = re.findall(r"([\d,]+) states generated, ([\d,]+) distinct states found", text)
    progress = re.findall(r"Progress\((\d+)\).*?([\d,]+) distinct states found", text)
    depth = re.findall(r"depth of the complete state graph search is (\d+)", text)
    if stopped:
        result = stopped
    elif "[ok] No violation found" in text:
        result = "PASS"
    elif "found a counterexample" in text or "[violation]" in text:
        result = "FAIL"
    else:
        result = "ERROR"
    distinct = finished[-1][1] if finished else (progress[-1][1] + "+" if progress else "?")
    d = depth[-1] if depth else (progress[-1][0] + "+" if progress else "?")
    trace = len(re.findall(r"^State \d+:", text, re.M))
    extra = f" trace={trace} states" if result == "FAIL" else ""
    print(f"{main} {prop}: {result} distinct={distinct} depth={d} wall={wall:.0f}s{extra}", flush=True)


def main(argv):
    minutes = 30.0
    temporal = False
    pairs = []
    i = 0
    while i < len(argv):
        if argv[i] == "--minutes":
            minutes = float(argv[i + 1])
            i += 2
        elif argv[i] == "--temporal":
            temporal = True
            i += 1
        else:
            pairs.append(argv[i])
            i += 1
    for pair in pairs:
        m, p = pair.split(":", 1)
        run(m, p, minutes, temporal)


if __name__ == "__main__":
    main(sys.argv[1:])
