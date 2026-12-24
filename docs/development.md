# Development

## Build

oi needs only Zig 0.17.1 (`mise install`). SQLite and quickjs-ng are vendored and compiled by Zig, so there is no C toolchain to set up.

```sh
zig build                       # debug build: zig-out/bin/oi
zig build -Doptimize=small      # release build
zig build lib                   # liboi and oi.h
zig build test                  # unit tests, plus the architecture guard
zig build guard                 # architecture boundaries only (fast)
zig build perf -Doptimize=fast  # latency budgets against a release build
zig build e2e                   # end-to-end tests (offline, no API key)
```

`zig build guard` runs [scripts/check_boundaries.py](scripts/check_boundaries.py), which enforces the invariants that
[architecture.md](architecture.md) states but the compiler cannot see. `zig build test` includes it, so a boundary
break fails the tests:

- `src/harness.zig` imports nothing but `std` (its decisions must stay replayable);
- `src/wire/` adapters import only an explicit allowlist (`config`, `catalog`, `json`, `util`, `media`,
  `subscription`, `llm`, `std`, and the wire layer itself), and never name the `Kernel` type in code;
- nothing outside `src/wire/` imports it except `llm.zig` and `oi.zig`;
- the transitive import closure of `src/wire/` and `src/plane/` never contains a client (`serve`, `rpc`, `main`,
  `cli/`);
- no module imports itself;
- `include/oi.h`'s `enum oi_event_kind` matches `Kernel.Update.Kind` member for member and value for value.

`zig build perf` runs [scripts/check_perf.py](scripts/check_perf.py): medians for `--version`, `--help`, `sessions`
and one real `-p` turn against the mock provider, each with a ceiling, plus a relative check against
`scripts/perf_baseline.json` that applies only to the same optimize mode and platform. A passing run rewrites the
baseline, so a regression can never become the new normal.

`src/fuzz_tests.zig` holds property tests for the parsers that are written by hand here: the regex engine, the SSE
reader, the JSON reader and writer, glob, and frontmatter. Each one derives inputs from a fixed seed, so the same
inputs run everywhere, and asserts an invariant rather than a golden output:

- nothing panics, reads out of bounds, or fails to terminate (the debug build's safety checks turn those into test
  failures), and every compile or parse is matched by its deinit;
- a successful regex match has real offsets, `find` and `isMatch` agree, and iteration yields non-overlapping
  matches in order;
- SSE parsing gives the same events however the stream is chunked;
- whatever the JSON reader accepts, the writer turns into a document `std.json.validate` accepts and the reader
  reproduces.

`-Dfuzz-iters=N` sets the inputs per property (default 400, which keeps `zig build test` fast). CI runs the same
tests with `-Dfuzz-iters=20000` as a longer sweep. `std.testing.fuzz` is deliberately not used: this Zig version's
test runner returns immediately from it unless the run was started with `-ffuzz`, so a fuzz-only target would never
execute in CI.

Cross-compile with `-Dtarget`, such as `x86_64-windows-gnu`, `aarch64-macos` or `aarch64-linux-musl`. `-Dversion=1.2.3` stamps a version.

## Web UI

`oi serve --web` serves `web/`, a Solid app built into one gzipped HTML file that `zig build` embeds when `web/dist/index.html.gz` exists. Without it, the binary serves a page that says how to build it, so Zig alone still builds oi.

```sh
bun install
bun run build:web               # web/dist/index.html.gz, then zig build
bun run dev:web                 # Vite on :5173, proxying the API to oi serve on :4096
```

For the dev server, run `oi serve --port 4096` (or set `OI_SERVE_URL`) and open `http://localhost:5173/#token=<token>`.

## Testing

The end-to-end suite also needs `python3`, `curl`, `sqlite3` and a C compiler. It runs against a scripted mock provider (`OI_MOCK_SCRIPT`, with requests recorded to `OI_MOCK_RECORD`), a local stand-in for all four LLM APIs, fake MCP servers, and the terminal UI driven through a pty.

A mock script line with `"agent": "<profile>"` answers that sub-agent, and `"delay_ms"` delays the response, so parallel sub-agents finish in a known order. `{"error": "...", "status": 400}` makes the request fail with that error (for example a context overflow).

## Releases

Push a `v*` tag. `.github/workflows/release.yml` builds the web UI, runs the tests, cross-compiles every platform, smoke-tests each one natively, and publishes the binaries, `checksums.txt` and `latest.json`. The install scripts are served by the website (`website/public/install.sh`, `website/public/install.ps1`) and updated with it. Tags with a `-` suffix are prereleases, which the updater ignores.
