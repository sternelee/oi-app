# oi app

oi's native client, built with [nanoui](https://github.com/justrach/nanoui) in Zig: a desktop app, and the same app on iOS and Android ([docs/mobile.md](../docs/mobile.md)). It is a conversation with the oi kernel running **in the same process**, drawn as a native GPU window: no webview, no HTML, no JavaScript, and no `oi serve` daemon.

The TUI and web UI are unchanged; this is another client of the same kernel. Sessions, tools, approvals, sub-agents and swarms all run in the app process, against the same SQLite store the other clients use.

## Build and run

```sh
cd app
mise x -- zig build run
```

Zig 0.17.1 is required. The first build fetches the pinned nanoui revision; the kernel, quickjs-ng and SQLite are compiled from the repository beside the app (`../src`, `../third_party`), so run it from this checkout's `app/` directory.

```sh
# A local sample conversation, no kernel and no model calls
zig build run -- --demo

# Pick a project directory and appearance
zig build run -- --cwd ~/code/app --light

# Point the optional OS sandbox at an `oi` binary
zig build run -- --oi /path/to/oi

# Keep GUI configuration somewhere else (portable app, tests)
zig build run -- --config-dir ./app-config
```

Flags: `--demo`, `--settings`, `--cwd DIR`, `--config-dir DIR`, `--oi PATH`, `--light`, `--dark`, `--version`, `--help`.
`--oi` (or `OI_SANDBOX_HELPER`) is only the helper that Landlock/Seatbelt
re-executes; the agent itself is already in this process.

## Configuration

The app keeps its own configuration home, separate from the CLI's
`~/.config/oi`, so Settings can manage it without changing a terminal setup.
It sets `OI_CONFIG_DIR` before opening the kernel; `config.json`, `mcp.json`,
`projects.json`, `plugins/`, `commands/`, `agents/` and `AGENTS.md` all live
there.

Default locations:

- macOS: `~/Library/Application Support/oi-app`
- Windows: `%APPDATA%\oi-app`
- Linux: `$XDG_CONFIG_HOME/oi-app` (or `~/.config/oi-app`)
- iOS: the app's sandbox container, `Library/Application Support/oi-app`
- Android: the app's own data folder, `.config/oi-app` (Android starts an app with no `$HOME`; the app's folder stands in as its home)

Override with `--config-dir DIR` or `OI_APP_CONFIG_DIR`. The path is shown at
the right of the Settings tab bar. Provider API keys go to the OS keychain (or
the same 0600 fallback file the CLI uses), never into `config.json`.

## Settings

Press `⌘,` or the gear in the header. Three pages, switched by the tabs across
the top, all saved in the app's config directory:

- **Providers**: default model; add/edit/remove provider entries; built-in
  endpoints or custom API type, base URL and model ids; API keys stored as
  keychain references (or an env var reference).
- **MCP**: list, add, edit and remove stdio or streamable HTTP servers in the
  app's `mcp.json`; credentials are `{"env": ...}` or `{"keychain": ...}`.
- **Plugins**: add a `.js` file, enable/disable, edit `options` and allowed
  hosts, and remove plugins.

On iOS and Android there is no Plugins page, and an MCP server is added over
HTTP only: the form has no stdio transport, since a phone starts no server
processes. The provider form gives API type, Base URL and the API key a line
each, and has no env var field: a phone sets no environment.

Saving writes the file and restarts the in-process kernel. It refuses while a
turn is running; if the new configuration cannot open, the previous file is
restored and the old kernel is reopened.


## What it does

The UI shares its layout, palette and interactions with the web client (`web/src/`):

- **Projects in the sidebar**: collapsible, scrollable groups from the kernel's project store (and any directory sessions ran in), a **New session** button, hover action to start a session in a project, relative timestamps (`now`, `5m`, `3h`, `2d`), and amber/blue status dots for pending approvals and running turns. The footer shows the connection and version.
- **Home draft**: **New session** (`⌘N`) opens the centered *“What should we build in …?”* hero with a project picker. The session is created on the first prompt, so no empty conversations pile up.
- **Live turns** from the kernel's update sink: user bubbles (dashed for steers, with image counts), streaming markdown with a live caret, sub-agent activity, notes, and compact turn footers (`1.2k in · 420 out · $0.0800`).
- **Rewind & export**: a user message's `…` menu offers *Edit from here…* (confirming restores workspace files and puts the prompt back in the composer) and *Copy text*; the topbar's `…` menu exports a checkpoint or reloads the session.
- **Thinking** collapses to a quiet *Thought* row with the latest line as its preview, opening to a left-ruled muted block.
- **Tool calls** show a name badge, summary and status; expanding reveals the input (command, content, or a red/green highlighted diff) and the result, plus a link to a sub-agent's session.
- **Selectable conversation**: drag across answers, code and tool output to select it; ⌘C copies, and a drag never toggles a tool card.
- **Smooth scrolling**: a scroll that only moves the conversation reuses the last frame instead of rebuilding long messages; a floating button jumps back to the latest message.
- **Composer**: image attachments (PNG/JPEG/GIF/WebP up to 5 MB, via the clip button) shown as chips, `@path` file mentions, slash commands from `/commands`, queued prompts while a turn runs, and a Stop button.
- **Swarm sessions**: `/swarm <task>` starts a temporary parallel session in the same working tree and branch, even while a turn or another prompt is running. Several run at once; each appears as its own card with its state and, when it finishes, its report, and every swarm is also listed under its parent conversation in the sidebar. Click either to read that swarm's own conversation (live while it runs, its history after), read-only, with Back (or `⌘[`) returning to the parent. `/swarm` lists them, `/swarm stop <id|all>` (or Stop all) cancels them, and the app polls while one runs so reports land without a reload.
- **Inline approvals**: a warning callout above the composer shows the tool, summary, command or colored diff, what *Always allow* saves, and Reject / Always allow / Allow.
- **Model picker**: a three-column popup with Favorites and providers (connected first), searchable models, reasoning effort, and Standard/Fast speed.
- **Wide mode**: the sidebar's button hides it (`⌘\`). The button sits at the right of the sidebar's head while the sidebar is open, and at the left of the header while it is closed; on iOS and Android the sidebar starts closed.
- **Refresh** with `⌘R`, **focus composer** with `⌘K`, and **leave a swarm session** with `⌘[`.

## How it runs

`main.zig` opens one `Kernel` on the UI thread (`src/local.zig`) and attaches it to a `Client` (`src/client.zig`). The kernel is the same engine the CLI, HTTP daemon and C library use:

- `Kernel.open` reads the app's `config.json`, the project's `.oi/config.json` and the app's projects file, then opens the SQLite store. `OI_CONFIG_DIR` points the kernel at the app's own config home.
- `oi.plane.start` attaches plugins, skills, custom commands and the MCP supervisor.
- A prompt calls `agent.startPrompt`; model streams and tools run as kernel jobs. A main-thread timer pumps their completions and the kernel's update sink turns them into the messages the view already rendered.
- Approvals go straight to `Kernel.requestApproval`; the inline card answers with `Kernel.answer`. Swarms use `subagent.requestSwarm` in the same kernel.
- Closing the app declines open approvals, cancels running turns, pumps them to completion and closes the kernel.

There is no socket, no token, no daemon process and no HTTP serialization between the UI and the agent. Image attachments and checkpoints still use the same JSON shapes on the boundary.

## Tests and snapshots

```sh
mise x -- zig build test
./zig-out/bin/oi-app --demo --light --nanoui-snapshot=/tmp/oi-app.png
```

`--nanoui-script` can drive a snapshot through the UI:

```sh
./zig-out/bin/oi-app --demo --nanoui-script='click:Ask oi to do something…;type:hello;key:enter;live:2' --nanoui-snapshot=/tmp/oi-app.png
```

## Android and iOS

The same app builds for phones; what a phone changes is in
[docs/mobile.md](../docs/mobile.md).

```sh
# Android: zig-out/android/oi.apk (needs the SDK, the NDK and Java), then
# install and run it on the device adb sees
zig build -Dtarget=aarch64-linux-android
zig build run -Dtarget=aarch64-linux-android

# iOS Simulator: zig-out/ios/oi.app (needs Xcode), then install and run it
# in the booted Simulator. Zig 0.17.1 cannot target iOS as it ships: the
# script makes a patched copy of its lib folder and prints the flag for it.
zig build $(sh zig-pkg/nanoui-*/tools/ios/zig-lib.sh) -Dtarget=aarch64-ios-simulator
zig build $(sh zig-pkg/nanoui-*/tools/ios/zig-lib.sh) run -Dtarget=aarch64-ios-simulator
```

On a phone the kernel's model calls do not work yet: iOS has no root
certificates for `std.http.Client` to find, and nothing is signed for a
device. The app itself starts, opens the kernel and keeps its store inside
its own folder on both.

## Package (macOS)

```sh
sh macos/package.sh
# dist/oi.app, dist/oi-app-macos-arm64.zip, dist/checksums.txt
```

Set `VERSION=...` to name a release. The bundle is ad-hoc signed; distribute it with a Developer ID signature and notarization for public releases.

## Layout

- `src/main.zig`: opens the kernel client, creates the nanoui window.
- `src/local.zig`: the in-process engine: kernel lifecycle, requests, events, approvals, swarms, projects and checkpoints.
- `src/client.zig`: the view's interface to the engine; queues requests and pumps the kernel from the UI thread.
- `src/protocol.zig`: request and message shapes shared by the view and the engine.
- `src/app.zig`: sessions, the loaded conversation, swarm sessions, and the actions on them.
- `src/view.zig`: the sidebar, conversation, swarm cards, composer, model picker, approvals, and toast.
- `src/settings.zig`, `src/settings_state.zig`: the Providers / MCP / Plugins settings pages and their form state.
- `src/theme.zig`: the flat light and dark palettes.
- `src/markdown.zig`, `src/jsonx.zig`, `src/emoji.zig`: rendering and small readers.
- `src/tests.zig`: the demo conversation, sidebar layout, picker, and welcome state through nanoui's `ui.Tester`.
