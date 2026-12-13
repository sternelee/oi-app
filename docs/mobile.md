# Mobile: iOS and Android

The native app (`app/`) runs on phones with the same code and the same
in-process kernel: there is no `oi serve` daemon on a phone either. nanoui
brings the platform back-ends (UIKit and Metal on iOS, NativeActivity and
OpenGL ES on Android), the touch and keyboard handling, and the packaging
(`tools/ios/bundle.zig`, `tools/android/apk.zig`). This page is what was
measured, what a phone changes, and what is left to do.

## Status

Measured on 2026-12-13 with Zig 0.17.1, nanoui 0.14.13, Xcode 27.2, and the
Android SDK/NDK 36 / 28.

| Check | Result |
| --- | --- |
| Android APK builds from `app/` | Yes: `zig-out/android/oi.apk` (Debug, about 30 MB) |
| iOS app builds from `app/` | Yes: `zig-out/ios/oi.app` for the Simulator |
| Android, Honor MEY-AN00 (Android 16, arm64) | Launches; the real kernel starts and keeps its store in the app's folder |
| iOS Simulator (iPhone 16) | Launches with `--demo` and with the real kernel; layout stays inside the safe area |
| The kernel's HTTPS on iOS | **Fails**: `std.http.Client` finds 0 root certificates, every request ends in `TlsInitializationFailed` |
| The kernel's HTTPS on Android | Not measured (see below) |
| Android, saving a provider's API key in Settings | Failed with "The OS keychain would not store the API key"; fixed (no `$HOME` in the process environment), to be re-measured |
| iOS device | Not measured: needs a signing identity and a provisioning profile |
| nanoui 0.15.0 instead of 0.14.13 | Builds the desktop app, the APK and the `.app`; the app's tests pass unchanged |

## Building

```sh
cd app

# Android: zig-out/android/oi.apk, then install and run it on the device adb sees
zig build -Dtarget=aarch64-linux-android
zig build run -Dtarget=aarch64-linux-android

# iOS Simulator: zig-out/ios/oi.app, then install and run it in the booted Simulator
zig build $(sh zig-pkg/nanoui-*/tools/ios/zig-lib.sh) -Dtarget=aarch64-ios-simulator
zig build $(sh zig-pkg/nanoui-*/tools/ios/zig-lib.sh) run -Dtarget=aarch64-ios-simulator

# iOS device: link with Apple's linker, sign with your identity (see "Signing" below)
zig build $(sh zig-pkg/nanoui-*/tools/ios/zig-lib.sh) -Dtarget=aarch64-ios
```

What each needs:

- **Android**: the SDK with the NDK, build tools and the API 36 platform
  (`ANDROID_HOME`, `ANDROID_NDK_HOME`), and Java to sign the APK. The app
  runs on Android 10 (API 29) and later. Zig has no libc for Android, so the
  build links the NDK's; nanoui looks host names up with Android's resolver
  (`init.io` is already that wrapper, and the app hands it to the kernel).
- **iOS**: Xcode, for its SDK. Zig 0.17.0 and 0.17.1 cannot build any program
  for iOS as they ship (`std.process.can_replace`), so `tools/ios/zig-lib.sh`
  makes a patched copy of Zig's lib folder, under `~/.cache/nanoui/`, and
  prints the `--zig-lib` flag that uses it; it goes first. A Zig with the fix
  in its std needs nothing, and the script then prints nothing. A device's
  program is linked by `xcrun clang`, because an iPhone refuses a program
  Zig 0.17 links. Zig 0.17 makes iOS 18 the lowest version unless the target
  names one: `-Dtarget=aarch64-ios.15.0` (or `aarch64-ios.15.0-simulator`)
  reaches iOS 15.
- **Signing** is not wired up yet: `nanoui.ios.Options` takes `.sign` (an
  identity and a provisioning profile) and `.entitlements`, and
  `android.Options` takes `.keystore` for a release key. Until then the APK
  is signed with the debug key, and the `.app` ad hoc (enough for the
  Simulator).

The app's identifier is `dev.oi.app` on macOS, iOS and Android, the same as
the macOS bundle's.

`zig build test` exists for desktop targets only: the tests run on the build
machine, which a phone is not.

One thing that stops every non-Apple target at once: Zig 0.17 unpacks fetched
packages into `app/zig-pkg/`, and takes a directory there for a package that
is present. An incomplete unpack (an empty `http_zig-*/src/` was found once)
makes nanoui's build script fail with `unable to find module "http_zig"`.
Delete that directory; the next build unpacks the package again.

## What a phone changes

### There is no home directory on Android

Android starts an app with no `$HOME`. Everything the app and the kernel
derive from it would hang off the root of the file system, which is read
only: the first APK exited at once with `error: ReadOnlyFileSystem` (in
`adb logcat -s nanoui`), creating `/.config/oi-app`.

`main.zig` now sets `$HOME` to the app's own folder when the system gives
none (`ensureHome`, with `nanoui.path(.home)`), and `TMPDIR` to the app's
cache, since Android has no `/tmp`. iOS sets `$HOME` to the app's sandbox
container and keeps it.

Where things live:

| | iOS | Android |
| --- | --- | --- |
| Settings (`OI_CONFIG_DIR`) | `<container>/Library/Application Support/oi-app` | `<app data>/.config/oi-app` |
| Kernel session store | `<container>/.local/share/oi/oi.db` | `<app data>/.local/share/oi/oi.db` |
| Workspace (`cwd`) | `<container>` | `<app data>` |

The workspace is the app's own folder for now: choosing a folder with the
system's document picker is not done yet.

### iOS has no processes

An iOS app cannot fork or exec. The kernel runs these as child processes:
the bash tool and the shell (`src/tools.zig`, `src/shells.zig`), hooks
(`src/hooks.zig`), stdio MCP servers (`src/plane/mcp.zig`), the browser for
an OAuth login (`src/oauth.zig`), and the macOS `security` command for the
keychain (`src/secrets.zig`). Android can run `/system/bin/sh` and toybox
(no bash, git, rg or node), within SELinux's limits.

**Decision: on iOS, oi is a local agent without a shell.** It talks to the
model, runs plugins (QuickJS, in-process), MCP servers over HTTP, and the
file tools inside the app's sandbox. The bash tool, hooks and stdio MCP
servers are to be left out there, and with them their entries in the tool
list and the approval prompts. That switch is not implemented yet: today
those tools fail when called on iOS instead of being absent. Settings
already follows the decision, as listed under the screen below.

### The kernel's HTTPS needs root certificates on iOS

`src/transport.zig` uses `std.http.Client`, which verifies TLS with
`std.crypto.Certificate.Bundle`. Its `rescan` has no iOS case: it returns an
empty bundle without an error, and every request to a model API fails with
`TlsInitializationFailed` (measured in the Simulator: 0 certificates,
`example.com`, `api.anthropic.com` and `api.openai.com` all refused).

The fix, not done yet: embed a CA bundle (Mozilla's `cacert.pem`) and load
it when the system's scan finds nothing. The kernel already loads
`SSL_CERT_FILE` into the same bundle (`loadCustomCaBundle`), so the path is
there; what is missing is the embedded file and the fallback.

On Android, `rescan` reads `/system/etc/security/cacerts` by design. A probe
run from `adb shell` hung on its requests, which says nothing about the
certificates (the app's own requests have timeouts); this is to be measured
from the app with a provider configured. The embedded bundle makes it moot
on both platforms.

### The OS keychain is a file

With no `security` (iOS) or `secret-tool` (Android), a key goes to the
kernel's fallback: `<data dir>/secrets.json`, mode 0600, inside the app's
private folder, and `config.json` keeps only a reference to it
(`{"keychain": "provider:<id>"}`). The kernel refuses a plaintext `api_key`
in `config.json` by design (`src/catalog.zig`). Storing keys in the iOS
Keychain and the Android Keystore is left to do.

The fallback file is found through `$HOME` in the *process's* environment
(`src/secrets.zig` calls `getenv`). iOS sets it. Android sets neither
`$HOME` nor `$TMPDIR`, so on Android saving a provider failed with "The OS
keychain would not store the API key." until `main.zig` exported the app's
folder as `$HOME`, and its cache as `$TMPDIR`, into the process environment
as well as into the map it hands the kernel. That is to be re-measured on a
device by saving a provider in Settings.

### The app is suspended in the background

iOS suspends an app seconds after it leaves the foreground, in the middle of
a turn if one is running, and Android may do the same. Nothing pauses or
resumes a turn yet. nanoui 0.15.0 reports the app's activity
(`App.Options.on_activity`), which is the hook to start from: stop at a safe
point when the app goes away, ask the system for a moment to finish
(`beginBackgroundTask`, about 30 seconds), and continue in the foreground.

### The screen is narrow and driven by touch

`ui/ux` needs to adapt. Done so far:

- **The sidebar's button** lives in the sidebar: at the right end of its own
  head while it is open, and at the left end of the conversation's header,
  over where the sidebar opens, while it is closed (`sidebarToggle` in
  `view.zig`). It used to be the last button of the header.
- **On iOS and Android the sidebar starts closed** (`App.show_sidebar`,
  `app.zig`): a phone's screen has no room for a sidebar beside the
  conversation.
- **Settings has no side rail**: its pages are tabs across the top
  (`tabBar` in `settings.zig`), with the config directory at their right.
  The 228 pt rail took most of a phone's width.
- **Settings offers what a phone can use**: no Plugins page, and an MCP
  server is added over HTTP only, with no stdio transport (`pageShown` and
  `stdioOffered` in `settings.zig`). An entry that is already stdio keeps
  its own fields when edited.
- **The provider form fits a phone**: API type, Base URL and the API key
  have a line each, and there is no env var field, since a phone sets no
  environment (`sideBySide` in `settings.zig`).

Still to do, in the order found on the device:

1. On a narrow screen the sidebar should cover the conversation (a drawer
   with a scrim that a tap outside closes), not squeeze it: opened on a
   361 pt screen, the sidebar's 268 pt leave the conversation 92 pt.
2. The home hero's title does not wrap ("What should we build in" runs off
   the right edge). Provider id and Display name still share a line in the
   settings form (133 pt each on a phone), and one of its hints runs off the
   right edge ("API keys are never written to config.json").
3. Hover-only actions and right-click menus need a long-press or "more"
   equivalent; targets need to be at least 44 pt; `⌘` shortcuts have no
   keyboard to act on.

Touch: `adb shell input tap` (a press with no duration) was not taken for a
click by nanoui 0.14.13 on the test device; a 120 ms press was. A finger has
a duration, but watch for taps that do nothing when testing, and know that
nanoui 0.15.0 integrated the touch scroll, swipe and selection stack.

## Plan

1. **Packages** (done): the build wiring for both targets, the `$HOME`
   fallback, `Window.redraw()` instead of the macOS-only
   `redrawFromAnyThread()`, the sidebar's button and its default on phones.
2. **Usable**: the CA bundle fallback; the platform switch that leaves out
   bash, hooks and stdio MCP on iOS; the drawer; the narrow layout.
3. **Like an app**: pause and resume across backgrounding; the document
   picker for a workspace; attachments from the library or the camera;
   signing and release keys.
4. **Hardening**: the Keychain and the Keystore; local notifications for a
   turn that finished in the background.

nanoui 0.15.0 is a drop-in upgrade for this app (verified: the desktop build,
its tests, the APK and the `.app`), and brings the touch and lifecycle work
the phone needs; it has not been bumped in `app/build.zig.zon` yet.
