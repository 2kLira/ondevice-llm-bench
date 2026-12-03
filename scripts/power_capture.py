#!/usr/bin/env python3
"""Record SoC power with powermetrics, stamping every sample on arrival.

    sudo scripts/power_capture.py --out results/raw/<env>/powermetrics-burst

writes <out>.plist (the raw NUL-separated plists) and <out>.arrivals (unix
time at which each sample arrived, one per line). powermetrics runs on a
pseudo-terminal so it flushes each sample as it is produced; if it were
block-buffered, arrival times would not be sample times, and
analysis/benchkit/energy.py rejects captures that look like that.

Stops cleanly on SIGINT, SIGTERM, or when --stop-file appears. run_mac.sh
uses the stop file, so stopping does not need sudo again hours later.
"""

from __future__ import annotations

import argparse
import os
import pty
import select
import signal
import subprocess
import sys
import time
from pathlib import Path


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, required=True, help="path prefix, without extension")
    ap.add_argument("--interval-ms", type=int, default=100)
    ap.add_argument("--stop-file", type=Path, help="stop when this file exists")
    args = ap.parse_args()
    if os.geteuid() != 0:
        sys.exit("powermetrics needs root: run with sudo")

    args.out.parent.mkdir(parents=True, exist_ok=True)
    plist = open(args.out.with_suffix(".plist"), "wb")
    arrivals = open(args.out.with_suffix(".arrivals"), "w")

    master, slave = pty.openpty()
    proc = subprocess.Popen(
        ["powermetrics", "--samplers", "cpu_power,gpu_power", "-i", str(args.interval_ms), "--format", "plist"],
        stdout=slave,
        stderr=subprocess.DEVNULL,
    )
    os.close(slave)

    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    buf = b""
    samples = 0
    try:
        while not stopping:
            if args.stop_file and args.stop_file.exists():
                break
            ready, _, _ = select.select([master], [], [], 0.5)
            if not ready:
                continue
            try:
                chunk = os.read(master, 65536)
            except OSError:
                break
            if not chunk:
                break
            # A pty turns "\n" into "\r\n", and a pair can be split across two
            # reads; plist XML never needs "\r", so drop every one.
            buf += chunk.replace(b"\r", b"")
            # Each sample ends with </plist>; the next starts after a NUL.
            while b"</plist>" in buf:
                end = buf.index(b"</plist>") + len(b"</plist>")
                sample, buf = buf[:end].lstrip(b"\0\n"), buf[end:]
                now = time.time()
                if samples:
                    plist.write(b"\0")
                plist.write(sample)
                arrivals.write(f"{now:.6f}\n")
                samples += 1
                if samples % 50 == 0:
                    plist.flush()
                    arrivals.flush()
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
        plist.close()
        arrivals.close()
        print(f"power_capture: {samples} samples -> {args.out}.plist", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
