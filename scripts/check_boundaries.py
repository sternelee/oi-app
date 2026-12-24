#!/usr/bin/env python3
"""Architecture guard: the invariants docs/architecture.md promises.

The kernel owns I/O, state and enforcement; the execution planes above it
receive host functions and nothing else. That rule is what keeps the kernel
small enough to audit, and it is invisible to the compiler, so it is checked
here and wired into `zig build guard`.

Checks, each with the reason it exists:

1. `src/harness.zig` imports nothing but `std`. The harness decisions must be
   a pure function of their arguments, so a recorded turn can be replayed
   through them without I/O, a clock or an allocator.
2. The wire adapters (`src/wire/`) may import only an explicit allowlist: the
   shared contract (`config`, `catalog`, `json`, `util`, `media`,
   `subscription`), the module that defines that contract (`llm`), `std`, and
   each other. The list is a whitelist on purpose: a blacklist only names the
   modules that were dangerous yesterday, so a new kernel module would become
   importable without anyone deciding that it should be. Adding an import
   here is then a two-line diff someone reviews.
3. Wire code may not name the `Kernel` type at all (comments aside). The
   adapters receive a `wire.env.WireEnv`, which borrows only the config and
   the catalog. That the type graph below them is tangled is today's fact
   (catalog and transport themselves reach the kernel); what this rule
   guarantees is that no wire function can obtain or pass a kernel
   reference, which is what would let an adapter change state.
4. Nothing outside `src/wire/` may import it except `llm.zig` and `oi.zig`
   (the module root, for tests), so the adapter layer cannot spread.
5. The transitive closure of `src/wire/` and `src/plane/` must not contain a
   client (`serve`, `rpc`, `main`, `cli/`). A shared module pulled into an
   adapter or a plane must never drag a user-facing surface with it. The
   module graph is read as data, not by starting a compiler.
6. No file may import itself.
7. `include/oi.h` and `Kernel.Update.Kind` agree, member for member and value
   for value. The C enum is a hand-written copy of a Zig enum, and a member
   added to one and not the other either breaks C clients at runtime or
   silently truncates an event. No enumerator may be defined twice either,
   which is a mistake that only shows up when a C compiler reads the header.

Exits 2 with one line per violation, so CI shows the file and the reason.
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "src")

IMPORT_RE = re.compile(r'@import\("([^"]+)"\)')

WIRE_DIR = os.path.join("src", "wire")

# What a wire adapter may import, by module basename. `std` and the files in
# src/wire/ itself are always allowed. Adding a name here is a deliberate
# decision, which is the point.
WIRE_ALLOWED = {"config", "catalog", "json", "util", "media", "subscription", "llm"}

# Who may import src/wire/ from outside it.
WIRE_IMPORTERS = {"llm", "oi"}

# Client-facing modules: an adapter or a plane must never reach one, directly
# or through a shared module.
CLIENT_MODULES = {"serve", "rpc", "main"}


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


def strip_comments(text):
    return "\n".join(line.split("//")[0] for line in text.splitlines())


def read_source(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def imports_of(path):
    text = read_source(path)
    # strip line comments so a mention in prose is not a violation
    return [(spec, module_basename(spec)) for spec in IMPORT_RE.findall(strip_comments(text))]


def resolve_import(path, spec):
    """The file a spec points at, or None for std/build modules."""
    if spec in ("std", "c") or spec.startswith("build_options"):
        return None
    p = os.path.normpath(os.path.join(os.path.dirname(path), spec))
    if not p.endswith(".zig"):
        p += ".zig"
    return p


def closure(start_paths):
    """Every module reachable from `start_paths` through @import."""
    seen = set()
    stack = list(start_paths)
    while stack:
        cur = stack.pop()
        if cur in seen or not os.path.exists(cur):
            continue
        seen.add(cur)
        for spec in IMPORT_RE.findall(strip_comments(read_source(cur))):
            nxt = resolve_import(cur, spec)
            if nxt:
                stack.append(nxt)
    return seen


def in_dir(rel_path, prefix):
    return rel_path.startswith(os.path.join("src", prefix) + os.sep)


def check(problems):
    for path in sorted(walk()):
        rel_path = rel(path)
        own = os.path.basename(path)[: -len(".zig")]
        for spec, base in imports_of(path):
            if base == own:
                problems.append(f"{rel_path}: imports itself ({spec})")

            # Wire adapters: every direct import must be on the allowlist.
            if in_dir(rel_path, "wire"):
                if spec == "std" or base in WIRE_ALLOWED:
                    continue
                # a sibling file in src/wire/ is part of the layer
                target = resolve_import(path, spec)
                if target and os.path.dirname(target) == os.path.dirname(path):
                    continue
                problems.append(
                    f"{rel_path}: imports {spec} — a wire adapter may import only "
                    f"std, the wire layer itself, and {sorted(WIRE_ALLOWED)}"
                )

            # Only llm.zig and oi.zig may import src/wire/ from outside.
            target = resolve_import(path, spec)
            if (
                target
                and os.path.dirname(target) == os.path.join(SRC, "wire")
                and not in_dir(rel_path, "wire")
            ):
                if own not in WIRE_IMPORTERS:
                    problems.append(
                        f"{rel_path}: imports {spec} — only {sorted(WIRE_IMPORTERS)} may import src/wire/"
                    )

    # Wire code must not name the kernel type.
    wire_dir = os.path.join(SRC, "wire")
    if os.path.isdir(wire_dir):
        for name in sorted(os.listdir(wire_dir)):
            if not name.endswith(".zig"):
                continue
            path = os.path.join(wire_dir, name)
            code = strip_comments(read_source(path))
            if re.search(r"\bKernel\b", code):
                problems.append(
                    f"{rel(path)}: names the Kernel type — a wire adapter receives "
                    "wire.env.WireEnv and must not obtain a kernel reference"
                )

    # Adapters and planes must not reach a client, directly or through a
    # shared module.
    for layer in ("wire", "plane"):
        d = os.path.join(SRC, layer)
        if not os.path.isdir(d):
            continue
        starts = [os.path.join(d, n) for n in os.listdir(d) if n.endswith(".zig")]
        reach = closure(starts)
        for p in sorted(reach):
            name = os.path.basename(p)[: -len(".zig")]
            if name in CLIENT_MODULES or os.path.dirname(p) == os.path.join(SRC, "cli"):
                problems.append(
                    f"{rel(p)}: reachable from src/{layer}/ — an adapter or plane must "
                    "not reach a user-facing client"
                )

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
