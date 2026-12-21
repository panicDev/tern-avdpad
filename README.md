# tern-avdpad

[![CI](https://github.com/panicDev/tern-avdpad/actions/workflows/ci.yml/badge.svg)](https://github.com/panicDev/tern-avdpad/actions/workflows/ci.yml)

A Tern plugin that manages Android virtual devices (AVDs) on the local machine and streams the device screen into Tern so you can touch it directly.

An "Emulators" panel discovers the Android SDK, lists and creates AVDs, starts, stops, wipes and deletes devices, and downloads system images. The screen is captured by `tern-avdpad-bridge`, which takes frames from the emulator's gRPC interface, encodes them as JPEG, and serves a local page shown in a Tern browser block. Clicks and keyboard input are sent back to the emulator along the same path.

## Requirements

| Component | Purpose | Notes |
|---|---|---|
| Tern | Host | Provides plugins, browser blocks and window routing. Install it from [docs.stencil.so/tern](https://docs.stencil.so/tern/). Browser blocks need WPE WebKit 2.0 or WebKitGTK 4.1 on Linux |
| macOS or Linux | Host OS | The screen bridge builds with `scripts/build.sh` and ships prebuilt lookup paths for macOS and Linux only. On Linux, glibc 2.28 or newer is required by Tern |
| Android SDK | Prerequisite for everything | Needs `emulator`, `platform-tools` (adb) and `cmdline-tools` (avdmanager, sdkmanager) |
| Java 17+ | avdmanager | Without Java you can only read devices and cannot create new ones. The panel's Setup page shows what is missing |
| Rust toolchain | Builds the screen bridge | Built automatically with `scripts/build.sh` the first time a screen is shown, taking about 1 to 3 minutes. You can also build it beforehand |
| avdslim (optional) | Slim launch | When it is on PATH and enabled in preferences, the emulator starts headless with a memory limit |

The SDK location is searched in `ANDROID_HOME`, `ANDROID_SDK_ROOT`, Android Studio's setting and the default install location, in that order. You can also set it by hand on the panel's Setup page. The AVD folder is resolved the same way (`ANDROID_AVD_HOME`, `ANDROID_USER_HOME`, the default location).

## Install

Install Tern first if it is not already on your machine. The official installer verifies Tern's signed release manifest:

```sh
curl -fsSL https://stencil.so/tern.sh | sh
```

Then install the plugin from GitHub with Tern's plugin installer:

```sh
tern plugin install github.com/panicDev/tern-avdpad
```

The repository is private while it carries the proprietary license. Git needs access through SSH or a credential helper. You can also pass the SSH URL directly:

```sh
tern plugin install git@github.com:panicDev/tern-avdpad.git
```

The plugin id is `tern-avdpad`. Tern installs a copy of the default branch into its plugin directory. To update that copy:

```sh
tern plugin install github.com/panicDev/tern-avdpad --force
```

To install a tagged release instead, clone the tag and install the checkout:

```sh
git clone --branch v0.2.0 --depth 1 https://github.com/panicDev/tern-avdpad.git
tern plugin install ./tern-avdpad
```

For local development, link this checkout in place:

```sh
tern plugin link /path/to/tern-avdpad
```

A linked checkout reloads on file changes and updates with `git pull`. Once installed:

- `tern-avdpad: Open Console` in the command palette opens the panel. `tern-avdpad: Open Device Screen` lists the devices and opens the screen of one when no panel is open.
- In the panel, `enter` starts the selected device. Once a device is running, `enter` opens its screen beside it, `s` stops it, `tab` switches between Devices, System images and Setup, `n` creates a new device, `d` deletes, and `r` refreshes. The legend at the bottom of the panel is the full list of keys.

The screen bridge starts the first time a device is running. Its binary, incremental build directory and each device's startup log live in Tern's plugin data directory (`$TERN_CONFIG_DIR/plugin-data/tern-avdpad`, or `~/.local/state/tern/plugin-data/tern-avdpad` on Linux and `~/Library/Application Support/Tern/plugin-data/tern-avdpad` on macOS when the variable is not set), not in this repository. Tern reloads all plugins whenever it sees any file change in a plugin directory, so the Rust build has to land outside the plugin directory. That is why `.cargo/config.toml` points `target-dir` to `/tmp/tern-avdpad-cargo-target`.

## Preferences

At the bottom of the panel's Setup page:

- **AVD home folder**: where AVDs are stored. Leave it empty to detect the location automatically.
- **Open a separate Android emulator window**: hidden by default, so the emulator's own window stays hidden and the screen is shown only inside Tern.
- **Launch through avdslim (slim mode)**: starts headless and requires `avdslim` on PATH. Falls back to launching the emulator directly when it is not found.
- **Save screenshots to**: the folder where device screenshots (the `p` key in the panel) are saved.

## Why `-grpc 0 -grpc-use-token`

The emulator writes a discovery file (gRPC port and token) into its run directory only when both flags are passed. The screen bridge reads that file to learn the port and token. Without it the bridge cannot connect and the UI shows only a blank area. `M.start` in `lib/android.luau` always passes both flags, whether it launches directly or through avdslim. Changing that makes the screen disappear.

## File structure

```
plugin.toml        id, block, styles
host.luau          host half: defines the console block, wires the message hook and unload hook
window.luau        window half: command palette entries, link routing
lib/android.luau   SDK detection, AVD create/edit/delete, start/stop, system images, environment check
lib/store.luau     shared model: polling, long-running tasks, screen bridge lifecycle, window half request/response
lib/bridge.luau    screen bridge subprocess: find or build the binary, JSON line protocol, device attach, page URL
lib/ui.luau        the console block UI
lib/window.luau    window half device picker, opening the screen, failure fallback
lib/field.luau     single-line text input text and cursor
lib/util.luau      paths, processes, formatting
native/            screen bridge (Rust): gRPC frame capture, JPEG encoding, axum page and WebSocket
native/proto/      Android's official emulator_controller.proto
console.css        panel styles
tests/             Luau tests, tests/fake_tern.luau stands in for the Tern runtime
scripts/build.sh   builds and installs the screen bridge
scripts/check.sh   Luau type check + tests + Rust fmt / clippy / test
scripts/live-check.py  verifies frame capture against a running emulator directly
```

Data flow. `lib/store.luau` polls `android.running()`, which reads the emulator's discovery file and is pure file work. When it sees a device turn `on`, it starts the bridge the first time it is needed. Each line on the bridge's stdout is an event (`ready`, `screen`, `screenshot`, `shutdown`), and `attach` and `detach` are sent to its stdin. The page address is `http://127.0.0.1:<port>/<token>/screen/<device id>`, the WebSocket is at `/<token>/ws/<device id>`, and the token is generated randomly for each session.

The window half never reads files or runs processes directly. It uses `cx.hosts:send` to ask the host half for the device list and to request starting a device. The host can be on another machine and the screen still works, because the browser block loads the host's localhost.

## Development

```sh
python3 tests/run.py                      # Luau tests (needs luau)
luau-lsp analyze --platform=standard --flag:LuauSolverV2=false \
  --definitions=@tern=tern.d.luau host.luau window.luau lib/*.luau tests/*.luau
tern plugin types .                        # regenerate ./tern.d.luau (Tern's type definitions)
sh scripts/check.sh                       # all checks
```

`tern.d.luau` is generated by the Tern version in use and is not committed. Tern 1.0.1's definitions use `declare extern type ... with`, which requires `--flag:LuauSolverV2=false` with current luau-lsp releases.

## Releases

Release notes live in [CHANGELOG.md](CHANGELOG.md). Each release is tagged `v<version>` with the matching version in `plugin.toml` and `native/Cargo.toml`. Release assets contain source only. The screen bridge builds locally on first use, so installs from `main` and tagged releases use the same binary path.

## License

Proprietary, all rights reserved. See [LICENSE](LICENSE). No permission is granted to use, copy, modify or distribute this code without the copyright holder's written consent.

Two pieces keep their own terms and are not covered by that notice. `native/proto/emulator_controller.proto` is Apache 2.0, Copyright (C) 2018 The Android Open Source Project. The optional apksim engine is a separate program fetched at run time, never vendored here.
