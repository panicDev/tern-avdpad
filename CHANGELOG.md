# Changelog

Notable changes are recorded here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
this project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- A folder browser in the console for choosing APKs, replacing the typed-path prompts for `Add APK…` in
  the Apps view and `Install APK…` on a running device. It lists folders and `.apk` files, and is driven
  with the arrow keys, Enter, left/Backspace to go up, and Escape to cancel.
- The APK picker remembers the last folder used in the plugin state and starts there again while it
  still exists.
- Dropping an `.apk` file on a block opens the console on the Apps view with the APK picker already
  on that file, so Enter adds it to the apksim catalog.
- An `In browser` button in the Apps view that opens the apksim catalog in the machine's own browser,
  where the page's `Upload APK…` button gets a native file picker.

### Changed

- The console no longer asks for an APK path as text.

## [0.2.0] - 2026-12-21

First public release as `tern-avdpad`.

### Added

- Android virtual device management: discover the Android SDK, list and create AVDs, start, stop, wipe and delete
  devices, and download system images.
- A screen bridge, `tern-avdpad-bridge`, that captures frames from the emulator's gRPC interface, encodes them as JPEG,
  and serves them to a Tern browser block. Touch and keyboard input go back to the emulator along the same path.
- A setup check that reports missing SDK components, Java, and emulator prerequisites.
- Preferences for the AVD home folder, a separate emulator window, `avdslim` slim launches, and the screenshot folder.
- An optional apksim engine in the Apps tab. It prefers a local `apksim` binary, then Docker or Podman with the pinned
  image, and opens an APK through the same browser block.
- Palette commands for the console, a device screen, and the apksim app screen.

### Changed

- The plugin id, block kind, command titles, bridge binary, and plugin data paths use the `tern-avdpad` name.
- Luau checks use the legacy solver flag required by Tern 1.0.1's generated type definitions.

### Fixed

- Type errors in the optional apksim UI and open path when a block context is absent.
- Luau tests no longer fail when Docker is absent while probing the apksim runtime.

[Unreleased]: https://github.com/panicDev/tern-avdpad/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/panicDev/tern-avdpad/releases/tag/v0.2.0
