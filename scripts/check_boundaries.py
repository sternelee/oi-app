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
4. `include/oi.h` and `Kernel.Update.Kind` agree, member for member and value
   for value. The C enum is a hand-written copy of a Zig enum, and a member
   added to one and not the other either breaks C clients at runtime or
   silently truncates an event. No enumerator may be defined twice either,
   which is a mistake that only shows up when a C compiler reads the header.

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


KIND_ENUM_RE = re.compile(r"pub const Kind = enum\(c_int\) \{(.*?)\n\s*\};", re.S)
C_ENUM_RE = re.compile(r"enum oi_event_kind \{(.*?)\n\};", re.S)


def zig_event_kinds(kernel_path):
    """[(name, value)] from Kernel.Update.Kind, in declaration order."""
    with open(kernel_path, encoding="utf-8") as f:
        text = f.read()
    m = KIND_ENUM_RE.search(text)
    if not m:
        return None
    out = []
    value = 0
    for line in m.group(1).splitlines():
        line = line.split("//")[0].strip().rstrip(",")
        if not line:
            continue
        if line.startswith("pub ") or line.startswith("fn "):
            break
        if "=" in line:
            name, _, val = line.partition("=")
            name, val = name.strip(), val.strip()
            if not name:
                continue
            value = int(val, 0)
        else:
            name = line
        # `@"error"` and `@"turn_end"` are Zig's escaped identifiers
        name = name.strip()
        if name.startswith('@"') and name.endswith('"'):
            name = name[2:-1]
        elif not name or not name.replace("_", "").isalnum():
            continue
        if not name:
            continue
        out.append((name, value))
        value += 1
    return out


def c_event_kinds(header_path):
    """[(name, value)] from enum oi_event_kind in oi.h."""
    with open(header_path, encoding="utf-8") as f:
        text = f.read()
    m = C_ENUM_RE.search(text)
    if not m:
        return None
    out = []
    value = 0
    for item in m.group(1).replace("\n", ",").split(","):
        item = item.split("/*")[0].strip()
        if not item:
            continue
        if "=" in item:
            name, _, val = item.partition("=")
            name, val = name.strip(), val.strip()
            if not name:
                continue
            value = int(val, 0)
        else:
            name = item
        out.append((name, value))
        value += 1
    return out


def check_c_abi(problems):
    """The C header mirrors the Zig enum; both must say the same thing."""
    kernel = os.path.join(SRC, "Kernel.zig")
    header = os.path.join(ROOT, "include", "oi.h")
    zig_kinds = zig_event_kinds(kernel)
    c_kinds = c_event_kinds(header)
    if zig_kinds is None:
        problems.append("src/Kernel.zig: Kernel.Update.Kind not found (did the enum move?)")
        return
    if c_kinds is None:
        problems.append("include/oi.h: enum oi_event_kind not found")
        return

    seen = {}
    for name, value in c_kinds:
        if name in seen:
            problems.append(f"include/oi.h: enumerator {name} is defined twice")
        seen[name] = value
        if name in seen and seen[name] != value:
            problems.append(f"include/oi.h: enumerator {name} has two values ({seen[name]}, {value})")

    zig_by_name = dict(zig_kinds)
    c_by_name = dict(c_kinds)
    for name, value in zig_kinds:
        want = "OI_" + name.upper()
        if want not in c_by_name:
            problems.append(f"include/oi.h: missing {want} for Kernel.Update.Kind.{name} = {value}")
        elif c_by_name[want] != value:
            problems.append(
                f"include/oi.h: {want} = {c_by_name[want]} but Kernel.Update.Kind.{name} = {value}"
            )
    for name, value in c_kinds:
        zig_name = name[len("OI_"):].lower()
        if zig_name not in zig_by_name:
            problems.append(
                f"include/oi.h: {name} = {value} has no Kernel.Update.Kind member (C clients would see an event no client can name)"
            )


def main():
    problems = []
    check(problems)
    check_c_abi(problems)
    if problems:
        print("architecture guard: %d violation(s)" % len(problems), file=sys.stderr)
        for p in problems:
            print("  " + p, file=sys.stderr)
        return 2
    print("architecture guard: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
