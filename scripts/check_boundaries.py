#!/usr/bin/env python3
"""Architecture guard: the invariants docs/architecture.md promises.

The kernel owns I/O, state and enforcement; the execution planes above it
receive host functions and nothing else. That rule is what keeps the kernel
small enough to audit, and it is invisible to the compiler, so it is checked
here and wired into `zig build guard`.

Three checks, each with the reason it exists:

1. `src/harness.zig` imports nothing but `std`. The harness decisions must be
   a pure function of their arguments, so a recorded turn can be replayed
   through them without I/O, a clock or an allocator.
2. The wire adapters (`src/wire/`) may not reach the kernel surface that
   stores state or starts work: importing `Kernel`, `Turn`, `Store`,
   `dispatch`, `tools`, `gate` or `plane` there would let a protocol adapter
   change a session instead of just encoding a request.
3. No file may import itself, and no module below `src/plane/` may import a
   client (`cli/`, `serve`, `rpc`), so a sandboxed plane cannot drive a
   user-facing surface.

Exits 2 with one line per violation, so CI shows the file and the import.
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src")

IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')

# (path prefix, forbidden module basenames, why)
RULES = [
    (
        os.path.join("src", "wire"),
        {"Kernel", "Turn", "Store", "dispatch", "tools", "gate", "plane", "serve", "rpc", "agent"},
        "a wire adapter encodes a request; it must not read or change kernel state",
    ),
    (
        os.path.join("src", "plane"),
        {"cli", "serve", "rpc", "main"},
        "an execution plane must not drive a user-facing client",
    ),
]


def module_basename(spec):
    """`../Store.zig` -> `Store`; `plane/plane.zig` -> `plane`."""
    base = spec.rsplit("/", 1)[-1]
    if base.endswith(".zig"):
        base = base[: -len(".zig")]
    return base


def walk():
    for dirpath, _dirnames, filenames in os.walk(SRC):
        for name in filenames:
            if name.endswith(".zig"):
                yield os.path.join(dirpath, name)


def rel(path):
    return os.path.relpath(path, ROOT)


def imports_of(path):
    with open(path, encoding="utf-8") as f:
        text = f.read()
    # strip line comments so a mention in prose is not a violation
    text = "\n".join(line.split("//")[0] for line in text.splitlines())
    return [(spec, module_basename(spec)) for spec in IMPORT_RE.findall(text)]


def check(problems):
    for path in sorted(walk()):
        rel_path = rel(path)
        own = os.path.basename(path)[: -len(".zig")]
        for spec, base in imports_of(path):
            if base == own:
                problems.append(f"{rel_path}: imports itself ({spec})")
            for prefix, banned, why in RULES:
                if rel_path.startswith(prefix + os.sep) and base in banned:
                    problems.append(f"{rel_path}: imports {base} — {why}")

    # 1. harness.zig stays pure
    harness = os.path.join(SRC, "harness.zig")
    if os.path.exists(harness):
        for spec, base in imports_of(harness):
            if spec != "std":
                problems.append(
                    f"{rel(harness)}: imports {spec} — harness decisions must stay "
                    "pure (only std), so they can be replayed without I/O"
                )
    else:
        problems.append("src/harness.zig is missing: the harness decisions were removed")


def main():
    problems = []
    check(problems)
    if problems:
        print("architecture guard: %d violation(s)" % len(problems), file=sys.stderr)
        for p in problems:
            print("  " + p, file=sys.stderr)
        return 2
    print("architecture guard: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
