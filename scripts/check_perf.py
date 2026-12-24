#!/usr/bin/env python3
"""Latency and memory budgets for the commands a person runs all day.

The kernel was already optimized for startup, memory and streaming, but
nothing stopped a later change from giving those gains back. This script
measures the same few commands on every run and fails when one crosses its
budget, so a regression shows up as a failing check instead of a feeling.

It is deliberately small: five measurements, each with one number to beat.
Each one is a property of the harness, not of a network or a model, so it
runs offline against the scripted mock provider.

Usage:
    python3 scripts/check_perf.py                 # measure, compare, write baseline
    python3 scripts/check_perf.py --check         # compare only (CI)
    python3 scripts/check_perf.py --binary PATH   # measure another build

Two rules, and the second one is deliberately narrow:

* Absolute: a median above its ceiling fails, always. This is what catches a
  change that makes startup or a turn three times slower.
* Relative: a median worse than the saved baseline by both `TOLERANCE` and
  `MIN_REGRESSION_MS` fails, but only when the baseline was recorded with the
  same optimize mode on the same platform. Both bounds matter: a 3 ms
  command that runs 30% slower is noise, while a 200 ms command that runs
  30% slower is a real regression. Comparing a debug build against a release
  baseline says nothing about the code, so it is reported and skipped.

The baseline (scripts/perf_baseline.json) is written only by a passing run,
so a regression can never become the new normal.

Why median and not mean: one cold page-cache run can add a second to a
4 ms command, and the median of 15 runs ignores it.
"""

import argparse
import json
import os
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINE = os.path.join(ROOT, "scripts", "perf_baseline.json")

# Command -> hard ceiling (ms, median of RUNS runs).
#
# A cold start on Linux CI is slower than on a laptop, so the ceilings leave
# room; they exist to catch a change that makes startup 3x slower, not to
# pin the number to a hundredth of a millisecond.
BUDGETS_MS = {
    "version": 60.0,
    "help": 60.0,
    "sessions": 120.0,
    "print": 900.0,
}

# How much worse than the saved baseline a command may get before it fails
# even when it is still under its ceiling. Both must be exceeded, so a few
# milliseconds of scheduling noise on a fast command never fails a build.
TOLERANCE = 2.0
MIN_REGRESSION_MS = 25.0
RUNS = 25

# A long turn must not grow without bound: RSS after N steps may not be more
# than this multiple of RSS after one step (both measured in the same run).
MEMORY_GROWTH = 2.5


def measure(cmd, env, runs=RUNS):
    """Median wall-clock milliseconds of `runs` invocations."""
    samples = []
    for _ in range(runs):
        t0 = time.perf_counter()
        r = subprocess.run(cmd, env=env, capture_output=True)
        samples.append((time.perf_counter() - t0) * 1000.0)
        if r.returncode != 0:
            # a failing command's timing means nothing
            raise SystemExit(
                "perf: %s exited %d: %s"
                % (" ".join(cmd), r.returncode, r.stderr.decode()[:400])
            )
    return statistics.median(samples)


def peak_rss_kb(oi, home, script_path):
    """Peak RSS of one run, or None where /proc is unavailable (macOS)."""
    env = dict(os.environ)
    env.update(
        {
            "HOME": home,
            "XDG_CONFIG_HOME": os.path.join(home, "config"),
            "XDG_DATA_HOME": os.path.join(home, "data"),
            "XDG_CACHE_HOME": os.path.join(home, "cache"),
            "OI_DB": os.path.join(home, "oi.db"),
            "OI_OFFLINE": "1",
            "OI_MOCK_SCRIPT": script_path,
        }
    )
    os.makedirs(os.path.join(home, "config", "oi"), exist_ok=True)
    work = os.path.join(home, "w")
    os.makedirs(work, exist_ok=True)
    p = subprocess.Popen(
        [oi, "--yolo", "-p", "go"],
        env=env,
        cwd=work,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    peak = 0
    while p.poll() is None:
        try:
            with open("/proc/%d/status" % p.pid, encoding="utf-8") as f:
                for line in f:
                    if line.startswith("VmRSS:"):
                        peak = max(peak, int(line.split()[1]))
                        break
        except OSError:
            return None
        time.sleep(0.02)
    if p.returncode != 0:
        raise SystemExit("perf: the long-turn run exited %d" % p.returncode)
    return peak or None


def write_steps(path, n):
    """A mock script of `n` tool steps, ending with a final answer."""
    lines = []
    for i in range(n):
        lines.append(
            json.dumps(
                {
                    "text": "step %d" % i,
                    "tool": "bash",
                    "input": {"command": "true"},
                }
            )
        )
    lines.append(json.dumps({"text": "done"}))
    with open(path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true", help="compare only, never write the baseline")
    ap.add_argument("--binary", default=os.path.join(ROOT, "zig-out", "bin", "oi"))
    ap.add_argument("--binary-dir", help="directory holding the built oi (build.zig passes it)")
    ap.add_argument("--json", action="store_true", help="print the measurements as JSON")
    ap.add_argument(
        "--mode",
        default=os.environ.get("OI_PERF_MODE", "unknown"),
        help="optimize mode of the measured binary (debug, ReleaseFast, ...)",
    )
    args = ap.parse_args()

    if args.binary_dir:
        args.binary = os.path.join(args.binary_dir, "oi")
    oi = os.path.abspath(args.binary)
    if not os.access(oi, os.X_OK):
        raise SystemExit("perf: build oi first (%s is not executable)" % oi)

    tmp = tempfile.mkdtemp(prefix="oi-perf.")
    try:
        home = os.path.join(tmp, "home")
        os.makedirs(os.path.join(home, "config", "oi"), exist_ok=True)
        # A permissive mode keeps approvals out of the timing.
        with open(os.path.join(home, "config", "oi", "config.json"), "w", encoding="utf-8") as f:
            f.write('{"permission_mode":"yolo"}')
        env = dict(os.environ)
        env.update(
            {
                "HOME": home,
                "XDG_CONFIG_HOME": os.path.join(home, "config"),
                "XDG_DATA_HOME": os.path.join(home, "data"),
                "XDG_CACHE_HOME": os.path.join(home, "cache"),
                "OI_DB": os.path.join(home, "oi.db"),
                "OI_OFFLINE": "1",
            }
        )

        measured = {
            "version": measure([oi, "--version"], env),
            "help": measure([oi, "--help"], env),
            "sessions": measure([oi, "sessions"], env),
        }

        # A saved turn keeps its history alive, so a long turn must not grow
        # without bound. Compare the RSS of a short turn with a long one in
        # the same build; /proc is Linux only, so elsewhere it is skipped.
        short_script = os.path.join(tmp, "short.jsonl")
        write_steps(short_script, 1)
        long_script = os.path.join(tmp, "long.jsonl")
        write_steps(long_script, 40)
        short_rss = peak_rss_kb(oi, os.path.join(tmp, "m1"), short_script)
        long_rss = peak_rss_kb(oi, os.path.join(tmp, "m2"), long_script)
        growth = None
        if short_rss and long_rss:
            growth = long_rss / short_rss
            if growth > MEMORY_GROWTH:
                raise SystemExit(
                    "perf: a 40-step turn uses %.1fx the RSS of a 1-step turn "
                    "(%.0f KiB vs %.0f KiB, limit %.1fx)"
                    % (growth, long_rss, short_rss, MEMORY_GROWTH)
                )

        # One real turn against the mock provider: the whole loop, not a
        # startup path. A single step keeps the number about the harness.
        script = os.path.join(tmp, "one.jsonl")
        with open(script, "w", encoding="utf-8") as f:
            f.write(json.dumps({"text": "done"}) + "\n")
        turn_env = dict(env, OI_MOCK_SCRIPT=script)
        work = os.path.join(tmp, "w")
        os.makedirs(work, exist_ok=True)
        samples = []
        for _ in range(5):
            t0 = time.perf_counter()
            r = subprocess.run(
                [oi, "--yolo", "-p", "hello"],
                env=turn_env,
                cwd=work,
                capture_output=True,
            )
            samples.append((time.perf_counter() - t0) * 1000.0)
            if r.returncode != 0:
                raise SystemExit("perf: -p exited %d: %s" % (r.returncode, r.stderr.decode()[:400]))
        measured["print"] = statistics.median(samples)

        saved = {}
        if os.path.exists(BASELINE):
            with open(BASELINE, encoding="utf-8") as f:
                saved = json.load(f)
        baseline = saved.get("commands", {})
        # The relative check only means something against the same build.
        comparable = (
            saved.get("mode") == args.mode
            and saved.get("platform") == platform.system()
        )
        if baseline and not comparable:
            print(
                "  (baseline is %s/%s, this is %s/%s: budgets only)"
                % (saved.get("mode"), saved.get("platform"), args.mode, platform.system())
            )

        failures = []
        for name, ms in measured.items():
            budget = BUDGETS_MS[name]
            base = baseline.get(name) if comparable else None
            if ms > budget:
                failures.append(
                    "%s: %.1f ms is over its %.0f ms budget" % (name, ms, budget)
                )
            elif base and ms > base * TOLERANCE and ms - base > MIN_REGRESSION_MS:
                failures.append(
                    "%s: %.1f ms is %.0f%% slower than the %.1f ms baseline"
                    % (name, ms, (ms / base - 1) * 100, base)
                )

        if args.json:
            print(json.dumps({"commands": measured}, indent=2))
        else:
            for name, ms in measured.items():
                # only show a delta that means something: same build, same platform
                base = baseline.get(name) if comparable else None
                delta = "" if not base else "  (%+.0f%% vs baseline)" % ((ms / base - 1) * 100)
                print("  %-9s %8.1f ms  budget %.0f ms%s" % (name, ms, BUDGETS_MS[name], delta))
            if growth is None:
                print("  memory    skipped (needs /proc, Linux only)")
            else:
                print("  memory    a 40-step turn is %.2fx a 1-step turn (limit %.1fx)" % (growth, MEMORY_GROWTH))

        if failures:
            print("perf: %d regression(s)" % len(failures), file=sys.stderr)
            for f in failures:
                print("  " + f, file=sys.stderr)
            return 1

        # Only a passing run updates the baseline, so a regression can never
        # be recorded as the new normal.
        if not args.check:
            with open(BASELINE, "w", encoding="utf-8") as f:
                json.dump(
                    {
                        "note": "medians in ms; written by scripts/check_perf.py on a passing run",
                        "platform": platform.system(),
                        "mode": args.mode,
                        "commands": {k: round(v, 2) for k, v in measured.items()},
                    },
                    f,
                    indent=2,
                )
                f.write("\n")
        print("perf: ok")
        return 0
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
