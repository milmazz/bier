#!/usr/bin/env python3
"""Capture the TLA+ that `quint verify --backend=tlc` hands to TLC.

`quint compile --target=tlaplus` fails on this model (the Apalache server
answers RST_STREAM), but the TLC backend translates it fine and writes the
module to a temporary directory that it deletes when TLC exits. This starts a
verify run with TMPDIR pointed at states/, copies the .tla and .cfg out as
soon as both exist, and stops the run.

    python3 scripts/export_tla.py MAIN

writes states/tla/MAIN.tla (module name as Quint generates it) and
states/tla/MAIN.quint.cfg (Quint's own cfg, which runs with -deadlock).
"""
import glob
import os
import shutil
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def find_file(main):
    for f in [os.path.join(ROOT, "wal_feed.qnt")] + sorted(glob.glob(os.path.join(ROOT, "configs", "*.qnt"))):
        with open(f) as fh:
            if f"module {main} {{" in fh.read():
                return f
    sys.exit(f"no module {main}")


def main():
    main = sys.argv[1]
    src = find_file(main)
    tmp = os.path.join(ROOT, "states", "tlc-tmp")
    out = os.path.join(ROOT, "states", "tla")
    shutil.rmtree(tmp, ignore_errors=True)
    os.makedirs(tmp)
    os.makedirs(out, exist_ok=True)
    env = dict(os.environ, TMPDIR=tmp)
    proc = subprocess.Popen(
        ["npx", "quint", "verify", src, f"--main={main}", "--invariant=ringWithinLimit",
         "--backend=tlc", "--tlc-config=tlc.json"],
        cwd=ROOT, env=env, stdout=subprocess.DEVNULL)
    try:
        deadline = time.time() + 600
        while time.time() < deadline:
            tlas = glob.glob(os.path.join(tmp, "quint-tlc-*", "*.tla"))
            cfgs = glob.glob(os.path.join(tmp, "quint-tlc-*", "*.cfg"))
            if tlas and cfgs:
                time.sleep(1)  # both are written before TLC is spawned
                shutil.copy(tlas[0], os.path.join(out, os.path.basename(tlas[0])))
                shutil.copy(cfgs[0], os.path.join(out, f"{main}.quint.cfg"))
                print(os.path.join(out, os.path.basename(tlas[0])))
                return
            if proc.poll() is not None:
                # The Apalache server sometimes drops the call (RST_STREAM)
                # while another run is using it: run this again.
                sys.exit("verify exited before writing the TLA+; run it again")
            time.sleep(0.2)
        sys.exit("timed out")
    finally:
        if proc.poll() is None:
            proc.kill()
            # TLC is java's child, not ours: stop it by its -metadir.
            subprocess.run(["pkill", "-f", f"metadir {tmp}"], check=False)


if __name__ == "__main__":
    main()
